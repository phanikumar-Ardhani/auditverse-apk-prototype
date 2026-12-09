-- AuditVerse AI Academy - hardened initial schema
-- Apply ONLY to a fresh/test Supabase project after reviewing the existing schema.
-- Do not paste into a live project that already has conflicting tables/policies.
-- This migration provides secure database foundations; the standalone HTML prototype
-- is not automatically connected to these tables or RPCs.

begin;

-- -----------------------------------------------------------------------------
-- 1. Profiles and role protection
-- -----------------------------------------------------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  role text not null default 'learner' check (role in ('learner', 'auditor', 'admin')),
  target_certifications text[] not null default array['CISA', 'ISO_27001']::text[],
  created_at timestamptz not null default now()
);

alter table public.profiles enable row level security;
drop policy if exists "Users read own profile" on public.profiles;
drop policy if exists "Users update own non-role profile fields" on public.profiles;
create policy "Users read own profile"
  on public.profiles for select to authenticated
  using (auth.uid() = id);
create policy "Users update own profile fields"
  on public.profiles for update to authenticated
  using (auth.uid() = id)
  with check (auth.uid() = id);

-- Column-level grants prevent authenticated clients from changing role.
revoke all on public.profiles from anon;
revoke insert, update, delete on public.profiles from authenticated;
grant select on public.profiles to authenticated;
grant update (full_name, target_certifications) on public.profiles to authenticated;

create or replace function public.handle_new_auditverse_user()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
begin
  insert into public.profiles (id, full_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name', ''))
  on conflict (id) do nothing;
  return new;
end;
$$;
revoke all on function public.handle_new_auditverse_user() from public, anon, authenticated;
drop trigger if exists on_auth_user_created_auditverse on auth.users;
create trigger on_auth_user_created_auditverse
  after insert on auth.users
  for each row execute function public.handle_new_auditverse_user();

-- -----------------------------------------------------------------------------
-- 2. Learning progress
-- -----------------------------------------------------------------------------
create table if not exists public.lesson_progress (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  lesson_id text not null,
  domain text not null,
  completed_at timestamptz not null default now(),
  unique (user_id, lesson_id)
);
alter table public.lesson_progress enable row level security;
drop policy if exists "Users manage own lesson progress" on public.lesson_progress;
create policy "Users manage own lesson progress"
  on public.lesson_progress for all to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);
grant select, insert, update, delete on public.lesson_progress to authenticated;
revoke all on public.lesson_progress from anon;

-- -----------------------------------------------------------------------------
-- 3. Exam questions and protected answer keys
-- -----------------------------------------------------------------------------
create table if not exists public.exam_questions (
  id text primary key,
  track text not null,
  domain text not null,
  question_text text not null,
  options jsonb not null,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  constraint exam_questions_options_array check (
    jsonb_typeof(options) = 'array' and jsonb_array_length(options) > 0
  )
);
alter table public.exam_questions add column if not exists is_active boolean not null default true;
alter table public.exam_questions enable row level security;
drop policy if exists "Authenticated users read questions" on public.exam_questions;
drop policy if exists "Authenticated users can read questions" on public.exam_questions;
create policy "Authenticated users read active exam questions"
  on public.exam_questions for select to authenticated
  using (is_active = true);
revoke all on public.exam_questions from public, anon, authenticated;
grant select on public.exam_questions to authenticated;

create table if not exists public.question_answer_keys (
  question_id text primary key references public.exam_questions(id) on delete cascade,
  correct_index integer not null check (correct_index >= 0),
  rationale text not null
);
alter table public.question_answer_keys enable row level security;
drop policy if exists "Block direct client access to answer keys" on public.question_answer_keys;
drop policy if exists "No direct client access to answer keys" on public.question_answer_keys;
create policy "No direct client access to answer keys"
  on public.question_answer_keys for all to anon, authenticated
  using (false) with check (false);
revoke all on public.question_answer_keys from public, anon, authenticated;

create table if not exists public.exam_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  track text not null,
  score_percent numeric(5,2) not null check (score_percent between 0 and 100),
  total_questions integer not null check (total_questions > 0),
  correct_count integer not null check (correct_count between 0 and total_questions),
  answered_count integer not null default 0 check (answered_count between 0 and total_questions),
  unanswered_count integer not null default 0 check (unanswered_count between 0 and total_questions),
  submitted_at timestamptz not null default now()
);
alter table public.exam_attempts add column if not exists answered_count integer not null default 0;
alter table public.exam_attempts add column if not exists unanswered_count integer not null default 0;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'exam_attempts_answer_counts_consistent') then
    alter table public.exam_attempts add constraint exam_attempts_answer_counts_consistent
      check (answered_count + unanswered_count = total_questions and correct_count <= answered_count);
  end if;
end $$;
alter table public.exam_attempts enable row level security;
drop policy if exists "Users read own exam attempts" on public.exam_attempts;
create policy "Users read own exam attempts"
  on public.exam_attempts for select to authenticated
  using (auth.uid() = user_id);
revoke all on public.exam_attempts from anon, authenticated;
grant select on public.exam_attempts to authenticated;

-- Server-side scoring counts EVERY active question in the selected track.
-- Missing answers count as incorrect; unknown question IDs and invalid options are rejected.
create or replace function public.submit_exam_attempt(
  p_track text,
  p_answers jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_user_id uuid := auth.uid();
  v_total integer := 0;
  v_answered integer := 0;
  v_correct integer := 0;
  v_score numeric(5,2) := 0;
  v_results jsonb := '[]'::jsonb;
  rec record;
  v_choice integer;
  v_is_correct boolean;
  v_answer_text text;
begin
  if v_user_id is null then
    raise exception 'Authentication required';
  end if;
  if p_track is null or length(trim(p_track)) = 0 then
    raise exception 'A valid exam track is required';
  end if;
  if p_answers is null or jsonb_typeof(p_answers) <> 'object' then
    raise exception 'Answers must be a JSON object keyed by question ID';
  end if;

  if exists (
    select 1
    from jsonb_object_keys(p_answers) as supplied(question_id)
    where not exists (
      select 1 from public.exam_questions q
      where q.id = supplied.question_id
        and q.is_active = true
        and (p_track = 'ALL' or q.track = p_track)
    )
  ) then
    raise exception 'Submission contains an unknown or out-of-track question ID';
  end if;

  if exists (
    select 1 from public.exam_questions q
    left join public.question_answer_keys k on k.question_id = q.id
    where q.is_active = true and (p_track = 'ALL' or q.track = p_track)
      and k.question_id is null
  ) then
    raise exception 'At least one active question in this track has no answer key';
  end if;

  select count(*) into v_total
  from public.exam_questions q
  where q.is_active = true and (p_track = 'ALL' or q.track = p_track);

  if v_total = 0 then
    raise exception 'No published questions with answer keys exist for this track';
  end if;

  for rec in
    select q.id, q.options, k.correct_index, k.rationale
    from public.exam_questions q
    join public.question_answer_keys k on k.question_id = q.id
    where q.is_active = true and (p_track = 'ALL' or q.track = p_track)
    order by q.id
  loop
    if rec.correct_index < 0 or rec.correct_index >= jsonb_array_length(rec.options) then
      raise exception 'Configured answer key is out of range for question %', rec.id;
    end if;
    v_choice := null;
    v_is_correct := false;
    if p_answers ? rec.id then
      v_answer_text := p_answers ->> rec.id;
      if v_answer_text is null or v_answer_text !~ '^[0-9]+$' then
        raise exception 'Answer for question % must be a non-negative integer option index', rec.id;
      end if;
      v_choice := v_answer_text::integer;
      if v_choice < 0 or v_choice >= jsonb_array_length(rec.options) then
        raise exception 'Answer option index is out of range for question %', rec.id;
      end if;
      v_answered := v_answered + 1;
      v_is_correct := (v_choice = rec.correct_index);
      if v_is_correct then v_correct := v_correct + 1; end if;
    end if;

    v_results := v_results || jsonb_build_array(jsonb_build_object(
      'question_id', rec.id,
      'selected', v_choice,
      'correct_index', rec.correct_index,
      'is_correct', v_is_correct,
      'answered', (v_choice is not null),
      'rationale', rec.rationale
    ));
  end loop;

  v_score := round((v_correct::numeric / v_total::numeric) * 100, 2);
  insert into public.exam_attempts (
    user_id, track, score_percent, total_questions, correct_count,
    answered_count, unanswered_count
  ) values (
    v_user_id, p_track, v_score, v_total, v_correct,
    v_answered, v_total - v_answered
  );

  return jsonb_build_object(
    'score_percent', v_score,
    'correct_count', v_correct,
    'answered_count', v_answered,
    'unanswered_count', v_total - v_answered,
    'total_questions', v_total,
    'details', v_results
  );
end;
$$;
revoke all on function public.submit_exam_attempt(text, jsonb) from public, anon;
grant execute on function public.submit_exam_attempt(text, jsonb) to authenticated;

-- -----------------------------------------------------------------------------
-- 4. Audit workpapers (user-owned prototype records)
-- -----------------------------------------------------------------------------
create table if not exists public.audit_workpapers (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  control_id text not null,
  domain text not null,
  control_objective text not null,
  control_frequency text not null,
  population_size integer not null default 1 check (population_size >= 0),
  sample_size integer not null default 1 check (sample_size >= 0),
  exceptions_count integer not null default 0 check (exceptions_count >= 0),
  tod_status text not null default 'Pending',
  toe_status text not null default 'Pending',
  updated_at timestamptz not null default now(),
  constraint audit_workpaper_sample_not_over_population check (sample_size <= population_size)
);
alter table public.audit_workpapers enable row level security;
drop policy if exists "Users manage own RCM workpapers" on public.audit_workpapers;
create policy "Users manage own RCM workpapers"
  on public.audit_workpapers for all to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);
grant select, insert, update, delete on public.audit_workpapers to authenticated;
revoke all on public.audit_workpapers from anon;

-- -----------------------------------------------------------------------------
-- 5. Knowledge source registry and uploaded extraction metadata
-- -----------------------------------------------------------------------------
create table if not exists public.knowledge_sources (
  id text primary key,
  publishing_body text not null,
  title text not null,
  version text not null,
  publication_date text not null,
  reliability_tier text not null,
  pillar text not null,
  access_license_status text not null,
  official_url text not null,
  verification_date date not null default current_date,
  review_status text not null default 'Pending Review'
);
alter table public.knowledge_sources enable row level security;
drop policy if exists "Authenticated users read authoritative sources" on public.knowledge_sources;
create policy "Authenticated users read knowledge sources"
  on public.knowledge_sources for select to authenticated using (true);
revoke all on public.knowledge_sources from public, anon, authenticated;
grant select on public.knowledge_sources to authenticated;

create table if not exists public.uploaded_documents_14pt (
  id uuid primary key default gen_random_uuid(),
  uploaded_by uuid not null references auth.users(id) on delete cascade,
  title text not null,
  publishing_org text not null,
  document_type text not null,
  publication_date text not null,
  applicable_version text not null,
  sections_headings text not null,
  relevant_clauses text not null,
  control_requirements text not null,
  risks_and_procedures text not null,
  evidence_requirements text not null,
  audit_methodologies text not null,
  examples_case_studies text not null,
  linked_pillar text not null check (linked_pillar in ('ITGC', 'ITAC', 'GRC', 'SAP GRC', 'ITGC & GRC', 'ITGC & ITAC', 'GRC (AI Governance)')),
  source_page_references text not null,
  review_flag text not null default 'Flagged for Manual Review',
  created_at timestamptz not null default now()
);
alter table public.uploaded_documents_14pt enable row level security;
drop policy if exists "Users manage own uploaded document extractions" on public.uploaded_documents_14pt;
create policy "Users manage own uploaded document extractions"
  on public.uploaded_documents_14pt for all to authenticated
  using (auth.uid() = uploaded_by)
  with check (auth.uid() = uploaded_by);
revoke all on public.uploaded_documents_14pt from anon, authenticated;
grant select, delete on public.uploaded_documents_14pt to authenticated;
grant insert (uploaded_by, title, publishing_org, document_type, publication_date, applicable_version, sections_headings, relevant_clauses, control_requirements, risks_and_procedures, evidence_requirements, audit_methodologies, examples_case_studies, linked_pillar, source_page_references) on public.uploaded_documents_14pt to authenticated;
grant update (title, publishing_org, document_type, publication_date, applicable_version, sections_headings, relevant_clauses, control_requirements, risks_and_procedures, evidence_requirements, audit_methodologies, examples_case_studies, linked_pillar, source_page_references) on public.uploaded_documents_14pt to authenticated;

-- -----------------------------------------------------------------------------
-- 6. Audit simulation templates, stages and user attempts
-- -----------------------------------------------------------------------------
create table if not exists public.audit_simulation_templates (
  id text primary key,
  title text not null,
  industry text not null,
  domain text not null,
  difficulty text not null check (difficulty in ('Beginner', 'Intermediate', 'Advanced', 'Expert')),
  scenario_brief text not null,
  is_published boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.audit_simulation_stages (
  id text primary key,
  template_id text not null references public.audit_simulation_templates(id) on delete cascade,
  sequence_no integer not null check (sequence_no > 0),
  title text not null,
  instructions text not null,
  stage_type text not null,
  is_published boolean not null default false,
  unique (template_id, sequence_no)
);

create table if not exists public.simulation_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  template_id text not null references public.audit_simulation_templates(id),
  status text not null default 'in_progress' check (status in ('in_progress', 'submitted', 'reviewed', 'abandoned')),
  started_at timestamptz not null default now(),
  completed_at timestamptz
);

create table if not exists public.simulation_stage_attempts (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid not null references public.simulation_attempts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  stage_id text not null references public.audit_simulation_stages(id),
  response jsonb not null default '{}'::jsonb,
  submitted_at timestamptz not null default now(),
  reviewer_score numeric(5,2),
  reviewer_feedback text,
  reviewed_at timestamptz,
  constraint simulation_stage_score_range check (reviewer_score is null or reviewer_score between 0 and 100)
);

alter table public.audit_simulation_templates enable row level security;
alter table public.audit_simulation_stages enable row level security;
alter table public.simulation_attempts enable row level security;
alter table public.simulation_stage_attempts enable row level security;

drop policy if exists "Authenticated users read published simulations" on public.audit_simulation_templates;
create policy "Authenticated users read published simulations"
  on public.audit_simulation_templates for select to authenticated
  using (is_published = true);
drop policy if exists "Authenticated users read published simulation stages" on public.audit_simulation_stages;
create policy "Authenticated users read published simulation stages"
  on public.audit_simulation_stages for select to authenticated
  using (is_published = true and exists (
    select 1 from public.audit_simulation_templates t
    where t.id = template_id and t.is_published = true
  ));
drop policy if exists "Users read own simulation attempts" on public.simulation_attempts;
create policy "Users read own simulation attempts"
  on public.simulation_attempts for select to authenticated
  using (auth.uid() = user_id);
drop policy if exists "Users create own simulation attempts" on public.simulation_attempts;
create policy "Users create own simulation attempts"
  on public.simulation_attempts for insert to authenticated
  with check (auth.uid() = user_id and exists (
    select 1 from public.audit_simulation_templates t
    where t.id = template_id and t.is_published = true
  ));
drop policy if exists "Users read own simulation stage attempts" on public.simulation_stage_attempts;
create policy "Users read own simulation stage attempts"
  on public.simulation_stage_attempts for select to authenticated
  using (auth.uid() = user_id);
drop policy if exists "Users submit own simulation stage responses" on public.simulation_stage_attempts;
create policy "Users submit own simulation stage responses"
  on public.simulation_stage_attempts for insert to authenticated
  with check (
    auth.uid() = user_id
    and exists (
      select 1 from public.simulation_attempts a
      join public.audit_simulation_stages s on s.id = stage_id
      where a.id = attempt_id and a.user_id = auth.uid()
        and a.template_id = s.template_id
        and s.is_published = true
    )
  );

revoke all on public.audit_simulation_templates, public.audit_simulation_stages from anon;
revoke all on public.simulation_attempts, public.simulation_stage_attempts from anon, authenticated;
grant select on public.audit_simulation_templates, public.audit_simulation_stages to authenticated;
grant select on public.simulation_attempts, public.simulation_stage_attempts to authenticated;
grant insert (user_id, template_id) on public.simulation_attempts to authenticated;
grant insert (attempt_id, user_id, stage_id, response) on public.simulation_stage_attempts to authenticated;
-- Deliberately no client UPDATE/DELETE grants or insert rights to reviewer evaluation fields.

-- -----------------------------------------------------------------------------
-- 7. Helpful indexes
-- -----------------------------------------------------------------------------
create index if not exists idx_lesson_progress_user on public.lesson_progress(user_id);
create index if not exists idx_exam_questions_track_active on public.exam_questions(track, is_active);
create index if not exists idx_exam_attempts_user_submitted on public.exam_attempts(user_id, submitted_at desc);
create index if not exists idx_audit_workpapers_user on public.audit_workpapers(user_id);
create index if not exists idx_uploaded_documents_user_created on public.uploaded_documents_14pt(uploaded_by, created_at desc);
create index if not exists idx_simulation_attempts_user_started on public.simulation_attempts(user_id, started_at desc);
create index if not exists idx_simulation_stages_template_sequence on public.audit_simulation_stages(template_id, sequence_no);
create index if not exists idx_simulation_stage_attempts_attempt on public.simulation_stage_attempts(attempt_id, submitted_at);

commit;

-- Deployment notes:
-- 1. Seed questions and answer keys using a trusted migration/administrative process.
-- 2. Never put answer keys or service-role credentials in browser code.
-- 3. The current standalone HTML prototype uses localStorage and is NOT wired to these tables.
-- 4. Add server-side storage policies and document parsers before enabling real uploads.
-- 5. Add a trusted reviewer/admin workflow before granting access to evaluation fields.
