# Intern setup: Ledger only, fresh Supabase project

Use this guide to run **only this Ledger app** against your own empty Supabase project. Teacher Diary, another repository, a production schema export, and student SSO are not required.

This standalone setup defines the missing school/user/access tables specifically for Ledger. It is not a claim to reproduce an existing production database. Use one school per project.

## What to run

| Step | File / action |
| --- | --- |
| 1 | Run [INSTALL_LEDGER_STANDALONE.sql](INSTALL_LEDGER_STANDALONE.sql) once in your new project's SQL Editor |
| 2 | Create an email/password user in Supabase Authentication |
| 3 | Edit the email in [standalone/PROVISION_USER.sql](standalone/PROVISION_USER.sql), then run it in SQL Editor |
| 4 | Register your project URL and public key in the existing PIN service |
| 5 | Serve this repo, enter your connection PIN, and sign in with your Auth user |

**Do not run the historical SQL files separately as well.** The generated installer includes the applicable ones in order. Do not run Teacher Diary's combined SQL, rollback 03, test SQL 04, `mock_schema.sql`, historical access backfill 07, or shared cross-app migrations 10/11 for this setup.

## 1. Prepare your own project

Create a fresh managed Supabase project. Use only fictional students, contacts and transactions while testing.

Keep these values available:

- Project origin: `https://<your-project-ref>.supabase.co`.
- Public publishable key (`sb_publishable_...`) or legacy anon JWT.
- An email/password account that you will create through Supabase Authentication.

Keep database passwords, secret keys and service-role keys out of the app, PIN service, Git and screenshots. The app needs only a public browser key; database policies enforce access.

## 2. Install the database

Open **your new project's SQL Editor**, paste the entire contents of [INSTALL_LEDGER_STANDALONE.sql](INSTALL_LEDGER_STANDALONE.sql), and run it.

The installer:

- Creates `schools`, `users` and `app_access`, with one generated school UUID and the name `Ledger Development School`.
- Builds Ledger transactions, audit data, students, fees, faculty, reporting and academic imports from the existing migrations.
- Seeds default categories and configures profiles without Teacher Diary tables/functions.
- Enables access policies and grants, retaining strict Ledger role checks from migration 09.
- Creates a private `receipts` bucket with authorized Ledger policies instead of leaving the legacy anonymous Storage policies enabled.
- Makes faculty report views use caller permissions/RLS.
- Refreshes the Data API schema.

Everything runs inside one transaction. An error rolls back the installation; if the SQL Editor leaves an aborted transaction open, run `ROLLBACK;` before retrying. Stop and report the complete error text rather than applying random later migrations.

This is a **fresh-install script**, not an upgrade or reset tool. It refuses to proceed when core application tables already exist, including on a second successful run. It does not drop existing data or replace managed Auth objects.

If you previously ran migrations on an unused project and its conflicting Ledger tables may be replaced, follow [LEDGER_UNUSED_PROJECT_RESET.md](LEDGER_UNUSED_PROJECT_RESET.md) and run the combined [REINSTALL_LEDGER_DISPOSABLE.sql](REINSTALL_LEDGER_DISPOSABLE.sql) instead. It archives the known conflicting objects and installs Ledger in one transaction, retaining Auth accounts and unrelated tables. Use a genuinely empty project if replacement is not authorized. Do not use `DROP SCHEMA public CASCADE` to bypass the guard.

Optional: rename the sole school through SQL Editor:

```sql
UPDATE public.schools SET name = 'My Ledger Test School';
SELECT id, name FROM public.schools;
```

The displayed connection name is configured separately in the PIN service. Keep the names consistent for clarity.

## 3. Create and authorize your login

In Supabase Authentication, create/invite an email/password user using an email you control. Ensure the account can sign in, including any required confirmation.

Open [standalone/PROVISION_USER.sql](standalone/PROVISION_USER.sql):

1. Replace `REPLACE_WITH_YOUR_AUTH_EMAIL` in the `v_email` declaration with that user's email. Leave the guard's placeholder comparison unchanged.
2. Keep `v_role := 'admin'` for the first development user so you can manage categories and settings.
3. Run the whole edited script in SQL Editor.

It finds the existing Auth account, creates/updates its public user and active Ledger role, and creates a profile. It stops if the email is still the placeholder, no matching Auth account exists, or the project does not have exactly one school. No passwords belong in this SQL file.

Repeat with another email for each additional authorized user. Signup by itself deliberately does **not** grant Ledger access. Browser users cannot modify their own access rows.

The inherited migration 09 treats principal/admin as operational accountant-capable roles; principal is not a strictly read-only role in this setup. Use `accountant` for ordinary entry testing and `admin` for full development setup.

## 4. Register your Supabase connection in the PIN service

Use the existing service's administration workflow to register your own project and choose/obtain a PIN. Its lookup response must be:

```json
{
  "success": true,
  "name": "My Ledger Test School",
  "config": {
    "url": "https://<your-project-ref>.supabase.co",
    "anonKey": "<your-public-publishable-or-anon-key>"
  }
}
```

The app already sends `POST https://expressjs-api-intranet-nameserver.onrender.com/api/config/get` with `{"uuid":"","pin":"<entered PIN>"}`. No code changes are needed for your project. The PIN service's administration endpoint is external to this repo; do not attempt to register a connection by guessing an API route.

Do not edit `.env`, `config.js`, or `config/schools.v1.json`; the current app does not use those files for connection discovery. See [SUPABASE_CONNECTION.md](SUPABASE_CONNECTION.md) for validation and caching behavior.

## 5. Run the app

From this repository:

```sh
python3 -m http.server 8000
```

Open [http://localhost:8000/index.html](http://localhost:8000/index.html). Internet access is needed for the PIN service, Supabase and CDN dependencies.

Enter your connection PIN, then sign in with the account you authorized in step 3. The PIN selects your database; email/password authenticates your user. They are separate credentials.

Validated public connection settings are cached in browser localStorage. If the app already has another connection, click **Change School** before entering your PIN. After changing your project's URL/key in the PIN service, reconnect instead of assuming reload will fetch it again. The app never stores the PIN.

Use a clean browser profile/origin for the new project: Ledger's student/transaction caches are not partitioned by project. Do not synchronize another project's local data into your new database.

Email/password login is sufficient for this guide. If testing Google login, enable/configure that provider in your project and allow the app's exact `index.html` redirect URL in Supabase Auth.

## 6. Confirm it works

1. Check the connection status references your own Supabase host.
2. Create a fictional student and fee assignment. Record a small fee payment; confirm matching rows in `fee_payments` and `transactions`.
3. Create a fictional faculty member and record an expense; confirm faculty payment history and a ledger expense.
4. Attach a small test receipt, then preview/download it. The bucket is private; the app downloads through the authenticated Storage API. Anonymous public attachment links are not supported by this installer.
5. Reload and sign in again; confirm your records load.
6. If using academic imports, download the app's template, import a small synthetic workbook and inspect the tagged batch before testing cleanup.

Useful SQL Editor checks:

```sql
SELECT id, name FROM public.schools; -- exactly one row
SELECT u.email, a.app_role, a.is_active
FROM public.users u JOIN public.app_access a ON a.user_id = u.id;
SELECT id, name, parent_id FROM public.categories ORDER BY id;
SELECT id, public FROM storage.buckets WHERE id = 'receipts'; -- public = false
SELECT to_regprocedure('public.import_academic_workbook(uuid,text,jsonb,text,date)');
SELECT to_regprocedure('public.list_academic_imports(uuid)');
SELECT to_regprocedure('public.delete_academic_imports(uuid,uuid[],boolean)');
```

Do not use **Continue Offline** to test cloud posting. It creates a local demo identity, not an authorized Supabase session.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Installer says core tables already exist | Use a fresh project, or the documented [unused-project reset](LEDGER_UNUSED_PROJECT_RESET.md) when replacing its Ledger data is authorized |
| Missing `schools`, `users` or `app_access` | Confirm you ran this new standalone installer, not just historical `migrations.sql` |
| PIN lookup fails | PIN record, service availability/CORS, HTTPS project origin, public key format |
| App connects to the wrong project | Change School and reconnect; use a clean profile if old application caches exist |
| Invalid login | Correct Auth project/account/password and any email confirmation requirements |
| Login succeeds but rows/writes are denied | Run the provisioning script for the correct Auth email in the same project; inspect active `ledger` access |
| Categories/settings cannot be changed | Provision the first development account as `admin` |
| Receipt upload/download denied | Correct bucket, authenticated account and active Ledger role; do not enable anonymous writes as a workaround |
| Missing RPC/schema cache error | Confirm the complete installer succeeded and you are connected to the installed project |

## Repository support and verification limits

The new standalone support files are:

- [standalone/00_bootstrap.sql](standalone/00_bootstrap.sql): Ledger-only identity/access foundation.
- [standalone/11_ledger_only.sql](standalone/11_ledger_only.sql): Ledger-only category/profile hardening and private receipt policies.
- [standalone/PROVISION_USER.sql](standalone/PROVISION_USER.sql): explicit staff provisioning.
- [scripts/build_standalone_installer.cjs](scripts/build_standalone_installer.cjs): assembles the checked-in installer from source migrations.
- [tests/standalone-install.test.cjs](tests/standalone-install.test.cjs): fresh database installation and allowed/denied workflow checks.

After modifying SQL sources, run:

```sh
npm install
npm run build:standalone
npm run test:standalone
```

These tests execute the application migrations in PGlite, mocking only managed Auth/Storage facilities. They check installation without Diary, explicit user provisioning, student/fee/faculty/import operations and access denial. They do not replace a real Supabase/browser smoke test of Auth, Storage, PIN-service registration or CORS.

The broader [SUPABASE_NEW_PROJECT_SETUP.md](SUPABASE_NEW_PROJECT_SETUP.md) describes the historical shared deployment and its dependencies. Use **this guide and the standalone installer** for the intern's fresh Ledger-only project. No additional shared schema is needed for this path. Student SSO/phone verification is a separate proposed feature, not a requirement for running Ledger.
