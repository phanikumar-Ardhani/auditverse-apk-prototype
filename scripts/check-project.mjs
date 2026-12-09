import { readFile } from 'node:fs/promises';
import vm from 'node:vm';

const html = await readFile('index.html', 'utf8');
const sql = await readFile('supabase/20261209000000_auditverse_hardened_init.sql', 'utf8');
const config = JSON.parse(await readFile('capacitor.config.json', 'utf8'));
const pkg = JSON.parse(await readFile('package.json', 'utf8'));

const scripts = [...html.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script\s*>/gi)]
  .map((match) => match[1])
  .filter((script) => script.trim());
if (scripts.length !== 1) throw new Error(`Expected one inline application script; found ${scripts.length}`);
new vm.Script(scripts[0], { filename: 'index.html:inline-script' });

const requiredHtml = [
  'Prototype / local workspace',
  'function escapeHTML(value)',
  'function submitExamAssessment()',
  'function renderSimulatorView()',
  'not a verified exam record'
];
for (const item of requiredHtml) {
  if (!html.includes(item)) throw new Error(`Missing expected application content: ${item}`);
}

const requiredSql = [
  'create or replace function public.submit_exam_attempt',
  'v_total - v_answered',
  'No direct client access to answer keys',
  'Users update own profile fields',
  'simulation_stage_attempts',
  'grant insert (attempt_id, user_id, stage_id, response)'
];
for (const item of requiredSql) {
  if (!sql.toLowerCase().includes(item.toLowerCase())) throw new Error(`Missing SQL safeguard: ${item}`);
}

if (config.webDir !== 'www') throw new Error('Capacitor webDir must be www');
if (!pkg.dependencies?.['@capacitor/core'] || !pkg.devDependencies?.['@capacitor/cli']) {
  throw new Error('Capacitor dependencies are missing from package.json');
}

console.log('PASS: Inline JavaScript parses successfully.');
console.log('PASS: Prototype/local-only disclosure and expected modules are present.');
console.log('PASS: Hardened SQL safeguards and simulation persistence schema are present.');
console.log('PASS: Capacitor configuration and package dependencies are present.');
console.log('NOTE: This is a static validation check, not a live Supabase, browser E2E, or Android build test.');
