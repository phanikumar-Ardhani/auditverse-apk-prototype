# AuditVerse AI Academy - Updated APK-ready prototype bundle

This bundle preserves the supplied standalone AuditVerse HTML prototype and applies a focused set of safety, database, and packaging improvements.

## What changed

### Application prototype
- Added a visible notice that this bundle is a local prototype and is not connected to the Lovable/Supabase application.
- Renamed the header role selector to **Demo persona** and removed claims that changing it enforces RBAC.
- Corrected administrator preview copy so it does not claim server-side authorization.
- Corrected exam result messaging: local practice attempts are not represented as real server-synced records.
- Confirmed the local score denominator is the full selected question set, so unanswered questions count as incorrect; the result also states the unanswered count.
- Added HTML escaping for user-uploaded document metadata/text, local audit log text, and CSV reconciliation output before those values are inserted into HTML templates.
- Removed the weak non-SHA fallback. SHA-256 now fails clearly if Web Crypto is unavailable rather than displaying a fake digest as SHA-256.
- Restricted local document indexing to text formats (TXT, CSV, MD, JSON, LOG, SQL) and added a 5 MB per-file limit. PDF and Office parsing is not implemented in this browser-only bundle and must be done by a trusted backend parser.
- Added a 10 MB limit and text-extension validation for local IPE file imports.

### Supabase SQL
- Replaced the original schema with a consolidated hardened initial schema.
- Added profile creation trigger and column-level profile grants so ordinary authenticated users cannot change their own role.
- Corrected the profile update policy to avoid querying the same RLS-protected table from inside its own policy.
- Protected answer keys from direct client access.
- Reworked exam grading to count every active question in the selected track; unanswered questions count as incorrect; unknown question IDs and invalid option indexes are rejected.
- Restricted execution of the grading function to authenticated users.
- Added user-owned simulation attempts and stage-response tables with RLS.
- Restricted client insert columns for simulation attempts so learners cannot submit reviewer scores or feedback.
- Added indexes and basic data constraints.

### Android packaging
- Set Capacitor `webDir` to `www`.
- Added a reproducible static asset copy step.
- Added a package manifest with pinned Capacitor package versions.
- Updated GitHub Actions to install dependencies, build web assets, create/sync Android, build a debug APK and upload it as an artifact.

## Local checks

Requirements: Node.js 20 or newer.

```bash
npm install
npm run check
npm run build
```

The `check` script parses the inline JavaScript and verifies key SQL, prototype disclosure, and Capacitor configuration safeguards. It is not a full browser end-to-end test.

## Important deployment warning

1. **Do not apply the SQL migration directly to your existing Lovable/Supabase production database.** It is intended as a reviewed initial schema for a fresh/test project. Existing project tables, policies, grants, triggers and functions must first be compared and reconciled.
2. This standalone HTML bundle still uses browser `localStorage`. It is **not wired to Supabase Auth, the database, Storage, Edge Functions or your existing React/Lovable project**.
3. The simulator persistence tables are schema foundations. The HTML simulator has not yet been integrated with those tables or server-side evaluation.
4. The AI Audit Lab in this bundle is not connected to a protected AI backend.
5. The Android workflow builds a **debug APK**, not a signed Play Store release. Release signing and app-store compliance are separate tasks.
6. Do not upload real customer, employee, financial, health or confidential audit evidence to this standalone prototype.

## Recommended next integration step

Compare this bundle with the latest GitHub/Lovable React project, then port the reviewed changes into that application in small migrations and tested commits. Keep the existing working authentication and recovery flows intact.
