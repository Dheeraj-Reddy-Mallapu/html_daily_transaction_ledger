# Reset an unused existing project for Ledger

Use this path when the project already has conflicting tables, **no apps use it**, and replacing its current Ledger data is authorized. It addresses both errors reported during setup:

- `relation "public.schools" does not exist` during user provisioning;
- `Fresh-project installer only: application tables already exist` during standalone installation.

## Run these steps

1. Open the intended Supabase project's **SQL Editor** and run the entire [REINSTALL_LEDGER_DISPOSABLE.sql](REINSTALL_LEDGER_DISPOSABLE.sql). It includes preparation and the full current Ledger installer in one transaction. Do not run `INSTALL_LEDGER_STANDALONE.sql` separately afterward.
2. Open [standalone/PROVISION_USER.sql](standalone/PROVISION_USER.sql), change the `v_email` declaration to your existing Supabase Auth email, leave its placeholder guard unchanged, keep `v_role := 'admin'`, and run the edited script in SQL Editor. Existing Auth accounts/passwords are retained. Create an Auth account only if you do not already have one.
3. Open Ledger, use **Change School**, enter the PIN registered to this project's URL/public key, and sign in with that email/password.

Use a clean browser profile or clear the app's site data before step 3 if it contains old test transactions, students or directories. The reset changes database records, not localStorage; stale browser data can otherwise be synchronized back into the new database.

The project URL/key and its PIN-service registration remain the same. Your Auth email/password remains the same. New application roles must be provisioned after reset; old roles do not automatically authorize the recreated Ledger.

## What the reset does

It creates a private `ledger_setup_backup` schema and **moves** an explicit list of conflicting Ledger objects there before creating fresh ones in `public`. Old rows are archived, not imported into the new Ledger:

- `schools`, `users`, `app_access`, `user_profiles`;
- `students`, transactions, revisions, activities, categories and tags;
- fee structures, assignments and payments;
- faculty, faculty categories, payments and reporting views;
- academic import tables and student section enrollments;
- known Ledger functions/overloads and remaining known Ledger sequences.

The new Ledger uses the current standalone schema, including school ownership, current student/fee/faculty fields, role policies and academic section enrollment support. You do not need the older `phone_number`/`grade_or_class` shape or a production schema export for this clean setup.

Unrelated tables such as `books`, `bs_*`, quizzes and Teacher Diary tables are not dropped or moved. Existing foreign keys/views that referenced an archived table continue referencing **that archived table**, not the newly created Ledger table. Those old app contracts are not migrated or guaranteed to work if you later start another app; this procedure is specifically for the confirmed unused project.

The reset does not delete `auth.users`, passwords, managed Auth functions, Storage buckets or stored files. It disables custom, non-internal triggers on `auth.users` **whose trigger function is in `public`**, recording their definitions and previous enabled state in the archive manifest. Such callbacks may expect the old user-table shape and break new signups. Triggers implemented in the managed `auth` schema remain enabled. After installation, use explicit Ledger provisioning instead of the old callbacks.

The installer recreates the repository's known receipt policies and makes `receipts` private. Other custom Storage policies are retained; inspect those before using real receipts. Old receipt files remain stored, but their archived attachment metadata is not restored into new transactions.

## Transaction and rerun behavior

The archive and fresh installation share one transaction. If preparation or installation fails, the transaction rolls back the moves, table creation and trigger changes together. If the SQL Editor leaves the connection in an aborted transaction, run `ROLLBACK;` before retrying. Report the first error instead of executing later fragments.

After a successful reset, the presence of `ledger_setup_backup` blocks a second reset so new work is not archived again accidentally. Do not delete that schema merely to bypass the guard. Do not manually run the internal source [standalone/prepare_disposable_reset.sql](standalone/prepare_disposable_reset.sql), use `DROP SCHEMA public CASCADE`, or reset managed Auth.

The archive is a record of moved tables/data, function definitions and disabled custom Auth callbacks. It is not a complete project backup or an automatic post-commit restore tool. Keep it out of the Supabase Data API's exposed schemas. Direct schema access is revoked from browser roles; existing dependent views can retain access paths to their old tables and should not be reused for the new Ledger.

## Check the result

Run these read-only queries from SQL Editor:

```sql
SELECT id, name FROM public.schools; -- one newly created school

SELECT table_name
FROM information_schema.tables
WHERE table_schema = 'ledger_setup_backup'
ORDER BY table_name;

SELECT kind, object_name
FROM ledger_setup_backup.object_manifest
ORDER BY kind, object_name;

-- Run after provisioning your admin email:
SELECT u.email, a.app_role, a.is_active, a.school_id
FROM public.users u
JOIN public.app_access a ON a.user_id = u.id
WHERE a.app_name = 'ledger';

SELECT id, public FROM storage.buckets WHERE id = 'receipts';
```

Then create one fictional student, fee assignment/payment and faculty expense, reload and verify persistence. See [INTERN_STANDALONE_LEDGER_SETUP.md](INTERN_STANDALONE_LEDGER_SETUP.md) for the normal login/PIN-service setup and full smoke checks.

## Repository verification

[REINSTALL_LEDGER_DISPOSABLE.sql](REINSTALL_LEDGER_DISPOSABLE.sql) is generated by `npm run build:standalone` from the same migrations as the fresh installer, preceded by the explicit archive preparation source. The current student section migration is included.

`npm run test:standalone` checks the generated files, a clean installation, reset over the supplied legacy column/constraint pattern, reset over the current installed schema, retained Auth/unrelated records, disabled legacy callbacks, admin provisioning and transaction rollback on preparation failure. Tests run in PGlite with mocked managed Supabase facilities. The actual Supabase reset and browser login still need to be executed in your own project; no remote database changes are made by generating these files.
