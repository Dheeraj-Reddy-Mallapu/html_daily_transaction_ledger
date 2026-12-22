# New Supabase project setup for School Accountant Ledger

Reviewed against this repository on 15 December 2026. This is an installation reference, not a record of migrations executed against a live project.

**For a fresh Ledger-only project, use [INTERN_STANDALONE_LEDGER_SETUP.md](INTERN_STANDALONE_LEDGER_SETUP.md) and [INSTALL_LEDGER_STANDALONE.sql](INSTALL_LEDGER_STANDALONE.sql).** These now supply a standalone bootstrap and Ledger-only hardening. The missing-schema warnings below describe the historical shared/Teacher Diary migration path, not the new standalone installer. Do not combine the two installation paths.

## 1. Fresh-project readiness

**The historical shared migration path below does not contain a complete production bootstrap.** Its migrations assume an existing shared school/Teacher Diary database. The new standalone installer has local database coverage but still requires a real Supabase smoke test. Running every `.sql` file alphabetically will not install the app correctly.

You need the shared schema prerequisites below, the Ledger migrations in dependency order, Auth and Storage configuration, user access provisioning, and a PIN-service entry pointing to the new project. Migration 11 has additional dependencies absent from this checkout. Resolve those before treating installation as complete.

The database migration design is **one school per project**. Selecting a different connection PIN can select another project; it does not make these migrations support multiple schools in one project. Preflight and Phase 3 require exactly one row in `public.schools`.

## 2. Create and configure the project

Create a Supabase project and retain its database credentials outside the browser app. Use the project's SQL Editor, or an administrative PostgreSQL connection, for installation. Tables created through SQL require deliberate RLS policies and grants; SQL Editor success does not prove browser access works. See [Supabase tables](https://supabase.com/docs/guides/database/tables) and [RLS](https://supabase.com/docs/guides/database/postgres/row-level-security).

Prepare:

- The HTTPS project origin, such as `https://<project-ref>.supabase.co`.
- A public `sb_publishable_...` key or legacy anon JWT for the browser configuration service. Never use a secret/service-role key there.
- Email/password Auth if using password login; configure email confirmation/delivery as appropriate for your deployment.
- Google Auth provider credentials if using Google login, and the actual app `index.html` URL as an allowed Auth redirect. Configure both local and deployed URLs if needed.
- The `public` schema available through the Data API, with required table, sequence, and function grants.
- A new browser profile/origin or cleared local application data when testing the new project: existing local data caches are not separated by project.

Supabase owns `auth.users`, its Auth functions/roles, and Storage infrastructure. Do not replace them with test mocks. Application user tables are separate from Supabase Auth; see [Supabase user management](https://supabase.com/docs/guides/auth/managing-user-data).

## 3. Shared schema required before Ledger migrations

Obtain and apply the production shared school/user/access migrations from the associated shared application. They are **not supplied here**. At minimum, the Ledger SQL references this contract:

| Object | Referenced requirements |
| --- | --- |
| `public.schools` | UUID `id` primary key; exactly one school row; a display name is useful |
| `public.users` | UUID `id` matching `auth.users.id`; `email`, UUID `school_id`; `role` for migration 07/11; `name` for migration 11 |
| `public.app_access` | `user_id`, `school_id`, `app_name`, `app_role`, `is_active`, `updated_at`; unique constraint on `(user_id, school_id, app_name)` |
| Shared RLS/grants | Authenticated users must be able to read the school/access information used by the app, without granting arbitrary users the ability to assign roles |
| User provisioning | Create corresponding `public.users` rows for authorized Auth accounts; assign access deliberately |

This is a dependency checklist, not a complete schema definition: the upstream schema can include enums, constraints, triggers, and additional columns. Do not copy the minimal PGlite test bootstrap as a production replacement.

Before continuing, check:

```sql
SELECT to_regclass('public.schools') AS schools,
       to_regclass('public.users') AS users,
       to_regclass('public.app_access') AS app_access;
SELECT id FROM public.schools; -- must return exactly one row
```

If the shared schema is unavailable, installation is blocked here until a production bootstrap is written and verified.

## 4. SQL execution order and complete file inventory

Run each applicable migration in full, inspect errors, and stop at the first failure. Do not keep running later files against a partially installed database. Review migration effects before running on a project containing other apps.

| Order | SQL file | Purpose and installation treatment |
| --- | --- | --- |
| 1 | [migrations.sql](migrations.sql) | Base categories, tags, students, transactions, revisions, activity history, profiles, indexes, and `receipts` bucket/policies. Required base. Initially installs permissive anonymous policies; later hardening and separate Storage review are necessary. |
| 2 | [migrations_fees.sql](migrations_fees.sql) | Base fee structures, payments, assignments, category frequency, and indexes. Required before Phase 3. Also starts with permissive anonymous policies. |
| 3 | [01_phase3_ledger_preflight_single_school.sql](01_phase3_ledger_preflight_single_school.sql) | Required prerequisite check: shared objects, one school, Ledger tables and existing ownership consistency. Permissive policies generate a warning; other failed checks can abort. |
| 4 | [02_phase3_ledger_migration_single_school.sql](02_phase3_ledger_migration_single_school.sql) | Required: ownership/user columns, backfill, foreign keys, context/audit triggers, authenticated Ledger RLS and grants. Requires `schools`, `users`, `app_access` already present. |
| 5 | [05_faculty_directory_salary_expenses.sql](05_faculty_directory_salary_expenses.sql) | Required for faculty: faculty directory/categories/payment history, context validation, RLS, reports, initial `pay_faculty_salary` RPC. |
| 6 | [06_fix_transactions_id_sequence_and_faculty_salary.sql](06_fix_transactions_id_sequence_and_faculty_salary.sql) | Transaction ID sequence/default and salary RPC correction. Run after 05; later 09 supersedes salary RPC implementation. |
| 7 | [07_fix_ledger_faculty_multi_user_access.sql](07_fix_ledger_faculty_multi_user_access.sql) | `public.users` profile backfill and faculty policies. Grants no Ledger access (older versions did; see section 5). |
| 8 | [08_fix_student_import_and_fee_assignments_rls.sql](08_fix_student_import_and_fee_assignments_rls.sql) | Student/fee ownership defaults, authenticated grants and RLS. Required before 09 in the repository's historical sequence. |
| 9 | [09_student_fee_faculty_expense_indexing.sql](09_student_fee_faculty_expense_indexing.sql) | Essential current schema: UUID student identity, fee assignment/payment links, discounts, status, person-linked transactions, strict access helpers/RLS, atomic fee/faculty RPCs, faculty reporting updates. |
| 10 | [10_diary_shared_students_faculty_rls.sql](10_diary_shared_students_faculty_rls.sql) | Shared-directory read policies for active Diary users and `has_diary_access()`. Apply for shared Diary/Ledger deployments and before the unmodified 11, which references this helper. Does not itself grant Diary users financial access. |
| 11 | [11_cross_app_consistency_and_hardening.sql](11_cross_app_consistency_and_hardening.sql) | Category seed/deduplication, profile alignment, shared Diary adjustments and function privilege hardening. **Requires extra upstream tables/functions; see section 6 before execution.** |
| 12 | [INSTALL_ACADEMIC_IMPORT.sql](INSTALL_ACADEMIC_IMPORT.sql) | Preferred combined academic installer after compatible 01–11 state. Contains 12 + 13, API assertions, schema reload, and an enclosing transaction. Does not install earlier dependencies. |
| Alternative 12a | [12_academic_year_import.sql](12_academic_year_import.sql) | Instead of the combined installer: academic import/enrollment/assessment/historical-payment tables, atomic workbook import, revised fee payment RPC handling historical collections. |
| Alternative 12b | [13_academic_import_tags_and_cleanup.sql](13_academic_import_tags_and_cleanup.sql) | Run after standalone 12: tagged import batches, ownership journal, cleanup/list RPCs, deletion protections, and five-argument import RPC used by the UI. |
| 16 | [16_app_access_library.sql](16_app_access_library.sql) | Shared projects with Library Tracker: lets `app_access` hold `app_name = 'library'` with role `librarian` or `admin` (re-adds the `app_name`/`app_role` checks with the old lists plus these). No data, grant or helper changes; Ledger helpers still need `app_name = 'ledger'`. Skip on standalone Ledger projects. |
| Provisioning | [roles_query.sql](roles_query.sql) | Example inserts for `public.users` and Ledger roles. Replace placeholders; execute only the intended role block per user. The file assigns accountant and then principal to the same example address if run unchanged. |
| Review only | [15_review_ledger_access_after_07.sql](15_review_ledger_access_after_07.sql) | Read-only list of Ledger `app_access` rows, for projects that ran the old 07 backfill. Changes nothing; see section 5. |
| Test only | [04_phase3_ledger_pglite_regression_single_school.sql](04_phase3_ledger_pglite_regression_single_school.sql) | Regression SQL for a disposable test harness. Not an installation migration. |
| Test only | [mock_schema.sql](mock_schema.sql) | Mock Auth functions/tables and dummy data. **Never run on a real Supabase project.** |
| Recovery only | [03_phase3_ledger_rollback_single_school.sql](03_phase3_ledger_rollback_single_school.sql) | Phase 3 rollback; not part of installation and not a complete rollback of later migrations. |

Choose **either** `INSTALL_ACADEMIC_IMPORT.sql` **or** standalone `12` followed by `13` for the academic step. Do not interpret “01–11” as including rollback 03 and test 04.

`INSTALL_ACADEMIC_IMPORT.sql` is generated from 12 and 13 by `node scripts/build_academic_import_installer.cjs`. Regenerate it when those source migrations change. Academic import is part of the current UI, and ordinary directory sync also reads `academic_import_changes`; do not omit 13 for a full current installation.

## 5. Access migration caveat: 07

Older versions of 07 gave every existing `auth.users` account an active Ledger `accountant` row in `public.app_access` (and re-activated deactivated Ledger rows), and added `OR TRUE` to the access helpers. On a project shared with LevelUp and Teacher Diary that made every teacher a Ledger accountant. The current 07 does neither: it only backfills `public.users` profile rows and re-asserts the faculty policies. Ledger access comes only from an active `app_access` row with `app_name = 'ledger'` that an admin adds (see [roles_query.sql](roles_query.sql)). Nothing grants Ledger access to new sign-ups.

If a project already ran the old 07, its rows are still there (09 made the helpers strict but did not remove rows). Run the read-only [15_review_ledger_access_after_07.sql](15_review_ledger_access_after_07.sql), then deactivate each Ledger row that should not exist using the template at the end of that file. It cannot be done automatically, because a row made by 07 looks the same as one an admin made.

Keep upstream signup triggers from granting privileged roles automatically. Review final function definitions from 09 when deciding each user's privileges; earlier file comments are not the final authority.

## 6. Migration 11 blockers and standalone Ledger deployment

The unmodified file assumes a richer shared installation. In addition to earlier Ledger migrations, it references:

- `public.users.name` and `public.users.role`.
- `public.slow_learner_entries`, including `student_uuid`.
- `public.notifications` for its `notify_principals()` implementation.
- Existing functions `public.protect_user_profile_fields()`, `public.rls_auto_enable()`, and `public.handle_new_auth_user()`.
- Shared helpers with these signatures: `public.is_school_admin(uuid)`, `public.get_app_role(text,uuid)`, `public.get_my_role()`, `public.has_app_access(text,uuid)`, and `public.is_app_admin(text,uuid)`.
- `public.has_diary_access()`, supplied by 10.

Several `ALTER`, `REVOKE`, and `GRANT` statements are unconditional: absent objects can abort the transaction. The optional `migration_audit_log` handling does not make all other dependencies optional.

For a shared deployment, install the real upstream Diary/shared schema first and then apply 11. For a Ledger-only deployment, prepare and test a separate adapted migration that retains the Ledger category seed, profile alignment and applicable security hardening while omitting or conditionally handling genuinely absent Diary objects. Such an adapted migration is **not included in this checkout**. Do not create empty dummy tables or permissive stub functions just to suppress errors.

Skipping 11 without a replacement is incomplete: academic imports require the `Fees` parent category, and normal fee references need the seeded category IDs to match the app's expected defaults. Its profile defaults and security changes also matter. After preparing the missing shared schema or tested adaptation, continue to the academic installer.

## 7. Database objects expected by the current app

| Area | Tables/views/functions |
| --- | --- |
| Identity/access | `schools`, `users`, `app_access`, `user_profiles`; `ledger_school_id`, `has_ledger_access`, Ledger role helpers |
| Ledger/audit | `transactions`, `transaction_revisions`, `activity_history`, `categories`, `tags`; context and append-only audit triggers |
| Students/fees | `students`, `fee_structures`, `student_fee_assignments`, `fee_payments`; student-context synchronization; `record_student_fee_payment` |
| Faculty | `faculty`, `faculty_expense_categories`, `faculty_expense_payments`; `record_faculty_expense`, compatibility `pay_faculty_salary` |
| Faculty reports | `faculty_salary_register`, `faculty_monthly_salary_report`, `faculty_department_expense_report`, `faculty_dashboard_summary` |
| Academic imports | `academic_import_batches`, `academic_enrollments`, `academic_import_assessments`, `academic_historical_payments`, `academic_import_changes`; import/list/delete RPCs and stale-import-write guards |
| Storage | Bucket `receipts`, Storage object policies; attachment metadata in transaction rows |

Important identity differences: `students.id` is the UUID introduced by 09; `admission_number` is the human student code. `student_fee_assignments.student_id` retains that code, while `student_uuid` links to UUID identity. `fee_payments.student_id` is a UUID after the upgrade. Do not replace these columns with identically named columns of different types.

Table/bucket names are currently fixed to `transactions` and `receipts` in the PIN connection application path. The configuration service supplies URL/key/name, not alternate schema names.

## 8. Provision authorized users

Create/invite the user through Supabase Auth, or allow sign-up according to your access policy. Ensure the resulting Auth UUID has its matching `public.users` row and an active `public.app_access` row for `app_name = 'ledger'` and the sole school's ID.

Use [roles_query.sql](roles_query.sql) as a template only:

1. Replace `user@example.com` with the actual Auth email.
2. Replace the all-zero example school UUID with the real school ID.
3. Choose one intended role block, such as accountant or principal. Do not run both for the same user unless intentionally changing their role.
4. Verify the Auth lookup returns one user; an `INSERT ... SELECT` can otherwise silently insert zero rows.
5. Check required upstream columns/defaults if your shared schema differs.

```sql
SELECT u.id, u.email, a.school_id, a.app_name, a.app_role, a.is_active
FROM auth.users u
LEFT JOIN public.app_access a ON a.user_id = u.id
WHERE u.email = '<actual-user-email>';
```

Self-registration and successful login alone do not prove Ledger authorization. Test using an ordinary authenticated account; the SQL Editor's privileged role is not representative of browser permissions.

## 9. Review receipt Storage separately

The base migration creates a **public** `receipts` bucket and grants object SELECT/INSERT/UPDATE/DELETE to both `anon` and `authenticated` for that bucket. Later Ledger table hardening does not automatically replace these Storage policies.

Before storing real receipts, decide who may read and write them, replace permissive object policies with school/role-aware policies appropriate to the single-school project, and choose public or private bucket visibility deliberately. The current UI can download through Storage and also records public URL metadata; verify both preview/download behavior and confidentiality if changing bucket visibility. Review receipt links and metadata behavior rather than assuming a policy change alone has been tested.

```sql
SELECT id, name, public FROM storage.buckets WHERE id = 'receipts';
SELECT policyname, roles, cmd, qual, with_check
FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects';
```

## 10. Register the new project with the PIN service

The frontend no longer uses `.env`, `config.js`, or `config/schools.v1.json` to select a connection. Register a school connection in the existing configuration service so an explicitly entered PIN resolves to:

```json
{
  "success": true,
  "name": "Your school name",
  "config": {
    "url": "https://<new-project-ref>.supabase.co",
    "anonKey": "<public browser key>"
  }
}
```

The app sends `POST https://expressjs-api-intranet-nameserver.onrender.com/api/config/get` with `{"uuid":"","pin":"<entered PIN>"}`. This repository does not contain the service's administration/write API or instructions for creating PIN records; use the service's actual admin mechanism. No SQL migration here creates that external registration.

Fetched public settings are cached in localStorage under `school_accountant_connection_v2`. Use **Change School** before testing a newly registered project, otherwise reloads will keep using the cached project. The PIN is not cached. See [SUPABASE_CONNECTION.md](SUPABASE_CONNECTION.md) for aliases, key/URL validation, timeout and cache behavior.

## 11. Read-only installation checks

Run after the dependency gaps above have been resolved and the applicable migrations have completed:

```sql
-- Exactly one school.
SELECT count(*) AS school_count FROM public.schools;

-- Required application tables: every installed value should be non-null.
SELECT name, to_regclass('public.' || name) AS installed
FROM unnest(ARRAY[
 'schools','users','app_access','user_profiles','transactions',
 'transaction_revisions','activity_history','categories','tags','students',
 'fee_structures','student_fee_assignments','fee_payments','faculty',
 'faculty_expense_categories','faculty_expense_payments','academic_import_batches',
 'academic_enrollments','academic_import_assessments',
 'academic_historical_payments','academic_import_changes'
]) AS t(name);

-- All five application RPC signatures must resolve.
SELECT to_regprocedure(
 'public.record_student_fee_payment(uuid,text,integer,integer,text,date,numeric,text,text,text,text)'
) AS fee_rpc,
 to_regprocedure(
 'public.record_faculty_expense(uuid,uuid,date,text,numeric,text,text,text,text,text)'
) AS faculty_rpc,
 to_regprocedure('public.import_academic_workbook(uuid,text,jsonb,text,date)') AS import_rpc,
 to_regprocedure('public.list_academic_imports(uuid)') AS list_rpc,
 to_regprocedure('public.delete_academic_imports(uuid,uuid[],boolean)') AS cleanup_rpc;

-- Current UI expects the five-argument import API, not the old overload.
SELECT to_regprocedure('public.import_academic_workbook(uuid,text,jsonb)') AS old_import_rpc;
-- old_import_rpc should be null.

SELECT id, name, parent_id, type, frequency, school_id
FROM public.categories ORDER BY id;

SELECT schemaname, tablename, policyname, roles, cmd, qual, with_check
FROM pg_policies WHERE schemaname IN ('public','storage')
ORDER BY schemaname, tablename, policyname;

SELECT c.relname, c.relrowsecurity, c.relforcerowsecurity
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind = 'r'
ORDER BY c.relname;

SELECT column_default FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'transactions' AND column_name = 'id';
-- Expect the sequence/default introduced by 06.
```

If PostgREST has not refreshed after schema changes, the combined academic installer already issues `NOTIFY pgrst, 'reload schema';`. A schema refresh does not fix missing objects, wrong signatures or permissions.

## 12. End-to-end acceptance

Use a disposable development project and approved test accounts before recording real financial data:

- Enter a real connection PIN; confirm the new host is used. Reload and confirm there is no new configuration-service request.
- Sign in with an authorized Ledger account; verify its school and active access row.
- Create/read a student and fee assignment, post a fee payment, and verify corresponding payment/transaction rows and reload persistence.
- Create/read faculty and post a faculty expense; verify both faculty payment and ledger transaction records.
- Upload, preview and download a receipt; verify unauthorized callers cannot write objects or view confidential files.
- Import a small academic workbook, list its tagged batch, preview cleanup, and verify duplicate/stale-cache handling using test data.
- Check that anonymous, inactive, teacher-only and wrong-school accounts cannot perform financial operations. Check intended principal/admin behavior separately.

`npm test` is mocked/local coverage, not proof that this project is correctly installed. PGlite scripts and regression SQL are test harnesses; they do not verify managed Supabase Auth, Storage, CORS, or a real deployment. Existing live verification reports describe previous environments and do not establish this new project's state.

A complete fresh-project deployment therefore remains dependent on obtaining the missing shared bootstrap and resolving migration 11's external dependencies or providing a tested Ledger-only adaptation.
