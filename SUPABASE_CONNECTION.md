# Supabase connection through the PIN service

Updated 15 December 2026. The previous mechanism is preserved in [SUPABASE_CONNECTION_BACKUP.md](SUPABASE_CONNECTION_BACKUP.md).

## Connection flow

The static browser app uses `school-connection.js` to retrieve public Supabase settings. `index.html` loads this module and the Supabase JavaScript SDK v2. It no longer loads `config.js`; startup no longer fetches `.env` or `config/schools.v1.json`. Those legacy files remain in the repository but do not select the active connection.

1. At startup, read `school_accountant_connection_v2` from localStorage and validate its contents again.
2. If valid, create the Supabase client directly from the cache. No configuration-service request or automatic default PIN is sent, including after OAuth redirects.
3. If no usable cache exists, show a password-style school connection PIN input.
4. On explicit submission, request configuration, normalize it, and construct a client before replacing the active connection.
5. Cache only normalized public settings. Clear the PIN input after the attempt. A failed lookup leaves the active client and cached connection intact.
6. **Change School** explicitly signs out, clears the cached connection and selected-school metadata, and prompts for another PIN.

## Configuration service contract

Send `POST https://expressjs-api-intranet-nameserver.onrender.com/api/config/get` with `Content-Type: application/json`:

```json
{"uuid":"","pin":"<PIN entered by the user>"}
```

Expected response:

```json
{
  "success": true,
  "name": "School display name",
  "config": {
    "url": "https://project-ref.supabase.co",
    "anonKey": "<public browser key>"
  }
}
```

| Value | Accepted fields, in priority order |
| --- | --- |
| Project URL | `url`, `projectUrl`, `supabaseUrl`, `project_url` |
| Public browser key | `anonKey`, `apiKey`, `supabaseAnonKey`, `anon_key` |
| Display name | Top-level `name`, otherwise `School Connection` |

The first nonempty string alias wins. The request has a 15-second abort timeout covering response/body processing. HTTP failures, `success` other than `true`, missing/malformed configuration, invalid JSON, and network failures are rejected. UI errors are generic and never include raw service responses or the PIN. The service must allow cross-origin POST requests from the app's host.

## Validation and persistence

URLs and keys are trimmed. URL normalization removes trailing slashes and a trailing `/rest/v1` or `/auth/v1`. Only an HTTPS origin is accepted, without embedded credentials, another path, a query, or a fragment. There is no HTTP localhost development exception.

Accepted keys are `sb_publishable_...` public keys or legacy JWTs whose decoded `role` is `anon`. Secret keys, service-role JWTs, other roles, and unknown formats are rejected. JWT decoding is only a misuse check; it does not verify signatures. Supabase validates requests server-side.

The cache contains `url`, `anonKey`, `schoolName`, and `version: 2`. It contains no PIN and has no automatic expiry. Reloads use this cache until Change School is selected, the cache becomes invalid, or browser storage is cleared. If localStorage cannot be written, the current connection still works but will need a PIN again after reload. Storage is specific to the browser profile and app origin.

The PIN is sent only in the POST body, never in a URL or analytics. Public connection settings are visible to browser users. Supabase RLS and RPC/Storage permissions remain the authorization boundary.

## Supabase client and application data

`applySchoolConnection()` creates `window.supabase.createClient(url, anonKey)` and shares it through `window.supabaseClient` and `window.App.supabase`. It resets the old Auth subscription and cached school access before initializing authentication for the new client. The transaction table remains `transactions` and the attachment bucket remains `receipts`.

Email/password and Google authentication continue through Supabase Auth. The app restores sessions with `getSession()` and handles auth changes with `onAuthStateChange()`. A service PIN selects the project; it does not sign the user into Supabase or grant a Ledger role. Existing `app_access` checks, database operations, fee/faculty RPCs, academic import RPCs, and Storage operations continue using the selected client.

Application data still uses the existing browser caches and synchronization logic. Changing a connection does not migrate or isolate those historical data caches; review local data before synchronizing with a different project. Continue Offline remains a local UI identity rather than a Supabase Auth session.

## Verification

Run `npm test` for the normal suite, including connection normalization, aliases, public/privileged key handling, explicit PIN requests, cache restoration, and rejected-response cache preservation. These use mocked requests; they do not validate the live service, CORS configuration, PIN validity, or project permissions. Serve the app over HTTP and enter a real PIN to verify the deployed connection end to end.
