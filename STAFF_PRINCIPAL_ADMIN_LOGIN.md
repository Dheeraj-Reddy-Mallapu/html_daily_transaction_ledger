# Login for principals, accountants and administrators

This guide describes the existing Ledger login for users who are not signing in as students or teachers. These users authenticate with Supabase Auth and receive an explicitly assigned Ledger role. No separate principal login screen is required.

## Supported accounts

| Ledger role | Intended use | Current authorization behavior |
| --- | --- | --- |
| `accountant` | Financial entry and school accounting | Passes accountant and reader checks |
| `principal` | School oversight and financial supervision | Passes principal, accountant and reader checks; currently allows operational writes |
| `admin` | School setup and administration | Passes admin, principal, accountant and reader checks |
| `super_admin` | Elevated administration | Passes the same Ledger role helper checks as admin; does not automatically grant access to other projects |

These are the supported roles in the standalone schema and provisioning script. A new title such as manager, trustee or office assistant can use an appropriate existing role, but merely adding that title to a profile does not create new permissions. A distinct role or read-only principal policy requires explicit SQL/policy changes.

**A principal is not read-only in the current implementation.** Migration 09's `is_ledger_accountant()` includes principal, admin and super_admin. Individual table policies and RPCs still govern each operation; passing a helper is not a blanket permission for every action.

## What identifies the user

The login uses an email/password account in the selected Supabase project's `auth.users`. Google login is also supported when that provider and redirect URL are configured in the project.

The staff member does not need a student admission number, registered student phone, OTP, teacher timetable, or faculty directory record. A row in `faculty` represents a directory/payment recipient; it does not by itself create a login account.

The school connection PIN selects the Supabase project. It does not identify the person or assign a principal/admin role. Each person should have their own Auth account and Ledger access row.

## Setup for a fresh Ledger-only project

First complete [INTERN_STANDALONE_LEDGER_SETUP.md](INTERN_STANDALONE_LEDGER_SETUP.md). The standalone installer creates the required application tables and policies. Run it only on a fresh dedicated project, not once per staff member. If setup is blocked by existing tables in a project no app uses and replacement is authorized, complete the [unused-project reset](LEDGER_UNUSED_PROJECT_RESET.md) before provisioning.

An authorized project administrator then provisions each person:

1. Create or invite the email/password user through Supabase Authentication. Complete any email confirmation required for sign-in.
2. Open [standalone/PROVISION_USER.sql](standalone/PROVISION_USER.sql).
3. Change only the `v_email` declaration's placeholder to the user's actual Auth email. Leave the placeholder guard comparison unchanged.
4. Set `v_role` to the intended role. For a principal:

   ```sql
   v_email text := 'principal@example.com';
   v_role text := 'principal';
   ```

   These lines are edits inside the supplied script, not a standalone SQL command. Use an actual email you control rather than the example.

5. Run the entire edited provisioning script in the same project's SQL Editor.
6. Check the output shows the intended email, school, role and `is_active = true`.

The script creates or updates the matching `public.users` record, active `public.app_access` entry for `app_name = 'ledger'`, and user profile. It does not create an Auth password. Rerunning it for an existing user can change their role and reactivate their access, so choose those values deliberately.

Use `admin` for the intern's initial setup account if category/configuration administration is needed. Assign subsequent accounts according to their responsibilities.

## Login steps for the user

1. Open the Ledger app.
2. Enter the school's connection PIN if no connection is already cached. Check that the displayed school is correct.
3. Sign in with the provisioned email and password, or the configured Google identity associated with the provisioned Auth account.
4. Use the dashboard according to the assigned Ledger permissions.

There is no role selector at login. The app reads the role from the database; editing a local profile label or browser storage must not grant a role.

**Continue Offline** uses a local demo identity and cannot prove principal/admin cloud access. Use a real authenticated account when testing permissions.

## Database records and permission checks

| Object | Responsibility |
| --- | --- |
| `auth.users` | Supabase identity, credentials and Auth session |
| `public.users` | Application user matching the Auth UUID and school |
| `public.app_access` | Ledger role, school scope and active status |
| `public.user_profiles` | Display/profile details; not the authority for the Ledger role |
| `public.schools` | The sole school in this standalone project |

For the current app, the user's `app_access` row must have the matching Auth UUID, correct school, `app_name = 'ledger'`, supported `app_role` and `is_active = true`. Supabase database policies and RPC checks enforce access. Successful authentication alone does not authorize Ledger operations.

The standalone installer deliberately provides no public role-assignment endpoint and no automatic signup-to-accountant trigger. A new signup must be provisioned explicitly. Ordinary browser accounts cannot update their own `app_access` role.

Check an account from SQL Editor:

```sql
SELECT au.id AS auth_user_id, au.email,
       u.school_id AS profile_school_id,
       a.school_id AS access_school_id,
       a.app_name, a.app_role, a.is_active
FROM auth.users au
LEFT JOIN public.users u ON u.id = au.id
LEFT JOIN public.app_access a
  ON a.user_id = au.id AND a.app_name = 'ledger'
WHERE lower(au.email) = lower('<actual-user-email>');
```

A missing access row or inactive row explains denied cloud operations even if the password is correct. Verify permissions through the signed-in browser as well: SQL Editor runs with administrative privileges.

## Changing or removing access

For a standalone project, an authorized project administrator can edit and rerun the provisioning script with the user's new role. Ask the user to sign out and back in so displayed role information is refreshed.

To disable Ledger access without deleting the Auth account or financial history, run a targeted update in SQL Editor:

```sql
UPDATE public.app_access a
SET is_active = false, updated_at = now()
FROM auth.users au
WHERE a.user_id = au.id
  AND a.app_name = 'ledger'
  AND a.school_id = public.ledger_school_id()
  AND lower(au.email) = lower('<actual-user-email>')
RETURNING a.user_id, a.app_role, a.is_active;
```

Check that the update affected the intended account. This disables subsequent database operations governed by active Ledger checks; it does not delete already cached browser data or necessarily remove the current Auth session. Revoke Auth sessions separately when required. The browser may continue showing cached information until refreshed/signed out.

Do not delete a principal/accountant's public user row as an access-management shortcut: audit and payment records can reference that UUID.

## Troubleshooting and verification

| Issue | Action |
| --- | --- |
| PIN accepted, password rejected | Confirm the Auth account exists in the selected project and the email/password/confirmation state is correct |
| Login works, financial data is empty or writes fail | Inspect active Ledger access and school scope, then test the relevant table/RPC policy |
| Principal can enter transactions | Expected under the current migration 09 role checks; a read-only principal requires a policy change |
| Admin role selected in profile but operations denied | Provision `app_access`; profile text is not authorization |
| Newly registered user has no permissions | Run the explicit provisioning script for that Auth email |
| Google account cannot access Ledger | Confirm its resulting Auth identity is the one provisioned in the selected project |
| Wrong school/project appears | Change School and enter the correct connection PIN; use a clean browser profile for independent development projects |

With fictional data, verify one principal and one accountant account can perform their intended operations, an admin can manage configuration, an unprovisioned signup is denied, and disabling access prevents further protected operations. The existing standalone database tests cover explicit provisioning and access denial; they do not establish every role-specific browser behavior.

No new migration is necessary to use the existing principal/accountant/admin roles after standalone installation. Student SSO, phone normalization and the separate student verification proposal are unrelated to this staff login flow. This document adds instructions only; it does not create accounts or change live database permissions.
