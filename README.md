# School Accountant – Income & Expense Manager

A browser-based school accounting app for daily income and expenses, student fees, and faculty salary payments. It uses plain HTML and JavaScript, Supabase for authentication/database/file storage, and localStorage for local records and caches.

## Features

- **Dashboard:** Income, expenses, balance, and faculty financial summaries.
- **Income and expenses:** Bulk entry, categories, subcategories, tags, bank amounts, cheque counts, and attachments.
- **Transaction management:** Search/filter records, edit transactions, view revision history, soft-delete/restore records, and export/import CSV.
- **Student directory:** Search and filter students, import student CSV files, and associate students with fee transactions.
- **Fee management:** Fee categories with monthly, yearly, or one-time frequency; individual and bulk student fee assignments; payment status, dues, student ledgers, and printable/CSV reports.
- **Receipts:** Print fee receipts with tuition, transport, and general fee layouts.
- **Faculty:** Directory with employee IDs, department/designation, salary, active/inactive status, CSV import/export, salary and expense payments, payment history, and printable/CSV financial reports.
- **Activity history:** Activity records and filters, subject to database access policies.
- **Authentication:** Email/password sign-in and registration, Google sign-in, and a “Continue Offline” option.
- **Cloud and local storage:** Supabase fetch/push operations, browser caches, and local fallback paths. Cloud writes depend on authentication, schema compatibility, and RLS permissions.

## Fresh Supabase project: Ledger only

Follow [INTERN_STANDALONE_LEDGER_SETUP.md](INTERN_STANDALONE_LEDGER_SETUP.md). Run the bundled [INSTALL_LEDGER_STANDALONE.sql](INSTALL_LEDGER_STANDALONE.sql), create and provision your Auth user, register your project in the existing PIN service, and run the app. This path needs no Teacher Diary repository or production shared-schema bootstrap. If an unused project already contains conflicting Ledger tables, use the [unused-project reset guide](LEDGER_UNUSED_PROJECT_RESET.md).

## Run locally

No build step or npm installation is required for the browser app. Use a modern browser and a static HTTP server. The Supabase JavaScript SDK v2 and PapaParse 5.4.1 load from CDNs, so loading these dependencies requires internet access.

1. Serve the repository, for example `python3 -m http.server 8000`.
2. Open [http://localhost:8000/index.html](http://localhost:8000/index.html).
3. Enter your school connection PIN. The app retrieves and validates public Supabase settings from the configuration service, then caches them in localStorage. Reloads reuse the cache without another service request. The PIN is never stored.
4. Sign in with Supabase Auth, or choose **Continue Offline** for local use. Use **Change School** to clear the connection cache and enter another PIN.

See [SUPABASE_CONNECTION.md](SUPABASE_CONNECTION.md) for the service contract, validation, cache behavior, and troubleshooting. The previous flow is preserved in [SUPABASE_CONNECTION_BACKUP.md](SUPABASE_CONNECTION_BACKUP.md). `.env`, `config.js`, and `config/schools.v1.json` are no longer used for connection discovery.

## Supabase setup

See [SUPABASE_SCHEMA.md](SUPABASE_SCHEMA.md) for table definitions, relationships, indexes, role policies, triggers, the salary RPC, reporting views, storage, and known app/schema compatibility gaps.

| File | Purpose |
| --- | --- |
| `migrations.sql` | Original ledger tables, student directory, audit/profile tables, and `receipts` storage bucket/policies |
| `migrations_fees.sql` | Fee tables and category frequency |
| `01_phase3_ledger_preflight_single_school.sql` | Preflight checks for the existing shared database |
| `02_phase3_ledger_migration_single_school.sql` | Single-school ownership, role helpers, authenticated RLS, and integrity constraints |
| `03_phase3_ledger_rollback_single_school.sql` | Phase 3 rollback |
| `04_phase3_ledger_pglite_regression_single_school.sql` | Regression checks |
| `05_faculty_directory_salary_expenses.sql` | Faculty tables, payment RPC, RLS, and reporting views |
| `roles_query.sql` | Example user/access provisioning queries; replace placeholder school/user values |

These files are not a complete fresh-project bootstrap. Phase 3 expects shared `public.schools`, `public.users`, and `public.app_access` tables and exactly one school. Inspect the existing database, run the preflight, apply Phase 3 after its prerequisites, then apply the faculty migration. `mock_schema.sql` is a test fixture, not a production migration.

Email/password authentication must be enabled in the Supabase project for those sign-in methods. For Google sign-in, configure the Google provider and allow the app's `index.html` redirect URL in Supabase Auth. Registering/signing in does not by itself provision the shared user record and active `ledger` app access required by Phase 3.

The original migrations grant permissive anonymous table/storage access. Phase 3 replaces policies for its protected ledger tables; student and receipt-storage policies require separate review. The supplied role helper currently includes principals in accountant permissions. Known salary integration gaps include transaction ID generation, faculty upsert conflict targets, and payment-mode casing; see the schema reference before relying on salary cloud writes.

## Imports, exports, and local data

- [test_students.csv](test_students.csv) shows student import columns: `admission_no`, `student_name`, `roll_number`, `class`, `section`, `father_name`, and `phone`.
- [test_fees.csv](test_fees.csv) shows student identifiers plus fee-name and fee-remarks columns for fee assignment imports.
- Faculty import provides a preview with validation and selectable rows; faculty directory and reports also support CSV export.
- **Export All Data (JSON)** currently exports only `transactions`, `nextId`, and an export timestamp. It does not back up the student/faculty directories, fee assignments, payment history, categories, tags, or activity/revision collections as separate datasets.
- JSON import replaces the local transaction collection. Browser localStorage belongs to the current browser profile and origin; changing the host/port or clearing browser data affects access to those local records.
- Receipt layouts currently contain hardcoded Delhi Secondary School branding in `app.js`; edit the receipt templates to change it.

## Code layout

| File | Responsibility |
| --- | --- |
| `index.html` | UI, styles, CDN dependencies, and application script loading |
| `app.js` | Configuration, auth, ledger, students, fees, receipts, local persistence, and Supabase synchronization |
| `dataService.js` | Faculty database operations, salary RPC calls, and local faculty/payment caches |
| `faculty.js` | Faculty forms, directory, CSV workflows, salary history, and reporting UI |
| `config.example.js` | Optional browser configuration template |
| `SUPABASE_SCHEMA.md` | Database reference derived from application code and SQL |

## Validation scripts

The self-contained milestone suite requires Node.js 20 or newer, with no dependency installation, network, browser, or Supabase credentials:

```sh
npm test
```

This executes current `app.js` functions and `dataService.js` in isolated Node VM contexts with mocked cloud calls and in-memory storage. It checks the ₹10,000 closing-balance example, student fee linkage/persistence, previous-year allocation, academic-year boundaries, soft cancellation, salary RPC payloads, and rejected writes. It does not prove browser behavior, actual database posting, RLS, receipt rendering, or synchronization.

The initial baseline has **8 passing tests and 4 executable TODO tests** exposing negative fee acceptance, duplicate receipts, salary mode casing, and missing offline salary ledger posting. TODO tests run their assertions and appear in the output, but do not fail the normal command. New failures outside these explicitly listed defects do fail it. To treat every known defect as a failure (the financial acceptance gate), run:

```sh
npm run test:strict
```

The strict command currently exits nonzero with those four failures. When fixing a defect, remove its TODO annotation and keep its regression assertion. See `tests/ledger.test.cjs`. The balance example posts salary amounts as ordinary expense transactions; salary service tests separately verify its current contract, not live SQL execution.

Legacy scripts are excluded from this suite: `test_phase3_pglite.mjs` imports `@electric-sql/pglite` and requires shared-schema SQL files outside this checkout. `test_batch_writes.js` references `syncService.js`, which is absent. They remain historical integration-test material, not passing coverage; repairing/replacing them with isolated database integration tests is a later task.

For a manual smoke check, serve the app, exercise offline transaction entry and reload persistence, then verify authenticated fetch/write flows against a configured development Supabase database. Check fee assignment/payment linkage, attachments, and faculty salary writes separately because their schemas and permissions differ.

## License

[MIT](LICENSE)
