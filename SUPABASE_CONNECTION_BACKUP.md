# How this app currently connects to Supabase

Code reference date: 15 December 2026. This describes the checked-in browser application; it does not verify the deployed database, policies, or credentials.

## Architecture

The app is a static HTML/JavaScript frontend. The browser connects directly to Supabase using the public anon key and, after sign-in, the user's Supabase Auth session. There is no application backend proxy in this connection path.

```text
index.html
  -> config.js + Supabase JavaScript SDK v2 (CDN)
  -> app.js: load initial configuration
  -> select/restore school -> config/schools.v1.json
  -> supabase.createClient(project URL, public anon key)
  -> Supabase Auth, database queries/RPCs, and Storage
```

`index.html` loads the SDK from `https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2`. It also loads `dataService.js`, `faculty.js`, `app.js`, and the academic import scripts. No build step is required.

## Configuration and precedence

On `DOMContentLoaded`, `app.js` runs `init()`, which awaits `loadEnvConfig()`:

1. Fetch `.env` from the same static host. If it contains both a URL and key, use it as the initial configuration.
2. Otherwise use `window.APP_CONFIG_ENV.supabase`, supplied by `config.js`.
3. When a school is selected, its entry in `config/schools.v1.json` overrides the initial URL/key and any provided table/bucket settings.

The supported `.env` values are:

```dotenv
SUPABASE_URL="https://your-project.supabase.co"
SUPABASE_ANON_KEY="your-public-anon-key"
SUPABASE_TABLE="transactions"
SUPABASE_BUCKET="receipts"
```

`SUPABASE_KEY` is accepted if `SUPABASE_ANON_KEY` is absent. Table and bucket default to `transactions` and `receipts`. These are browser-fetched values, not server-side environment variables.

**Current detail:** `index.html` already includes `<script src="config.js"></script>`. The README's statement that it does not load that file is outdated.

## School selection and client creation

`verifyAndConnectSchool(code)` trims and uppercases the code, fetches `config/schools.v1.json`, and looks up the matching entry. The entry must have `status: "active"`.

The current registry contains:

| School code | Name | Supabase project host | Table / bucket |
| --- | --- | --- | --- |
| `DPSS` | Delhi Public Secondary School | `ndajyhculegzhxqwythx.supabase.co` | `transactions` / `receipts` |
| `GHS` | Greenwood High School | `ndajyhculegzhxqwythx.supabase.co` | `transactions` / `receipts` |
| `PVN` | PVN | `kvwjpzowmqhwlehrbxwx.supabase.co` | `transactions` / `receipts` |

DPSS and GHS currently share a project. A school code selects connection configuration; it is not authentication or a database authorization boundary.

If no matching registry entry is available, only `DPSS` and `DEFAULT` can fall back to the initial `.env`/JavaScript configuration. An explicitly inactive entry is rejected.

The school connection creates the client with:

```javascript
supabaseClient = window.supabase.createClient(
    schoolConfig.supabaseUrl,
    schoolConfig.anonKey
);
window.supabaseClient = supabaseClient;
window.App.supabase = supabaseClient;
```

`app.js` uses its local client variable; `dataService.js` obtains the shared client from `window.supabaseClient`. The URL/table/bucket configuration is held in `APP_CONFIG.supabase`, also referenced by `supaConfig`.

The selected code and display metadata are saved under `school_accountant_school` in localStorage. On reload, the app re-fetches that school's configuration and recreates the client. An OAuth callback without a stored school tries DPSS. Otherwise, a new visitor sees the school-code overlay. `changeSchool()` signs out, clears the active client/session references and selected school, then returns to school selection.

## Authentication and authorization

After school connection, `checkSessionAndSetupAuth()` registers `auth.onAuthStateChange()` and calls `auth.getSession()` to restore the session. Client creation supplies no custom Auth options, so SDK defaults apply.

The UI supports email/password sign-in, sign-up, Google OAuth, and sign-out. Google redirects to `index.html` under the current app directory. The corresponding provider and redirect URL must be configured in the selected Supabase project. After session restoration, an OAuth access-token hash is removed from the address bar.

`checkUserProfile()` reads `user_profiles` and queries `app_access` for the authenticated user's `ledger` role, active status, and `school_id`. Signing in alone does not provision this access. Database row-level security (RLS) and RPC permissions must enforce actual access; frontend checks and school configuration are insufficient.

`resolveLedgerSchoolId()` prefers the access row's `school_id`, then a cached ID, then the first visible row in `schools`. This fallback makes database policies especially important when multiple schools share a project. Not every query explicitly filters by school.

## Database and file operations

| Area | Current connection path |
| --- | --- |
| Ledger | Direct queries/upserts against the configured transaction table; related writes to `fee_payments`, `transaction_revisions`, and `activity_history` |
| Directories and fees | Queries/writes to `students`, `categories`, `tags`, `fee_structures`, and `student_fee_assignments` |
| Faculty | `dataService.js` queries/writes `faculty`, `faculty_expense_categories`, and `faculty_expense_payments` |
| Student fee posting | `dataService.js` calls `record_student_fee_payment` |
| Faculty expense posting | `dataService.js` calls `record_faculty_expense` |
| Academic imports | `import_academic_workbook`, `list_academic_imports`, and `delete_academic_imports` RPCs; school-scoped reads of academic enrollment/payment and import-change data |
| Receipts/attachments | Supabase Storage in the configured bucket, normally `receipts` |

Attachment uploads convert local data URLs to blobs and use paths based on transaction ID, timestamp, and filename. The normal attachment upload path records storage paths and public URL metadata on attachments. Preview/download code uses Storage `.download()` when a storage path is available. Successful access depends on bucket and Storage policies; generating a public URL does not itself grant access.

## Synchronization and offline behavior

The app keeps browser localStorage caches for transactions, directories, fees, profiles, and other state. Cloud interaction uses explicit query/write functions rather than a Supabase Realtime subscription.

`syncAllFromSupabase()` can upload local fee structures, students, and fee assignments before fetching cloud data and refreshing local state. `pullOnly` suppresses these upload-first paths. Imported student/assignment ownership is checked through `academic_import_changes` so stale browser data does not recreate server-managed imports. Some school-scoped reads paginate in batches of 500; student uploads use batches of 50.

The separate **Push to Supabase** action loops over local transactions, upserts transaction rows, and uploads local attachments. Its implementation is narrower than a full sync: it does not itself push all related tables or insert revision rows, despite the confirmation message mentioning revisions.

**Continue Offline** creates a local UI identity (`admin@school.local`), not a Supabase Auth session. Several paths check connectivity and real authentication before writing, while local fallback behavior varies by feature. Local persistence is not a guarantee that every operation will later synchronize.

Creating the client or displaying a connection badge does not establish that database queries, RPCs, and storage operations all work. The badge reflects application state rather than a comprehensive health check.

## Running and diagnosing the connection

Serve the repository over HTTP, for example `python3 -m http.server 8000`, then open `http://localhost:8000/index.html`. Browser `fetch()` must be able to load the configuration files, and the CDN SDK must load before client creation.

For a connection problem, inspect the browser Network and Console panels in this order:

1. Check `config.js`, the SDK script, `.env`, and `config/schools.v1.json` requests. A missing `.env` can be harmless when fallback configuration is available.
2. Confirm the selected school is active and points to the intended project. Editing `.env` will not override a matching registry entry.
3. Check Auth responses and the restored session; for Google, verify provider and redirect configuration.
4. Inspect the failing database/RPC/Storage response. Check the user's active `ledger` access, RLS policies, expected tables/functions, and bucket policies in that project.

All configuration files served to the browser are public. Use public anon keys only; keep service-role keys and database passwords out of them. No key values are reproduced in this document.

For database structure and SQL history, see [SUPABASE_SCHEMA.md](SUPABASE_SCHEMA.md) and the migration files. Existing audit/verification reports describe earlier checks and are not proof of the current live deployment.
