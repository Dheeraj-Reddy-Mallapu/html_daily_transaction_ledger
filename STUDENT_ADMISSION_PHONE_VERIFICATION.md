# Student verification using admission number and phone number

Proposed feature specification, dated 15 December 2026. This document does not implement an endpoint, UI, database migration, or OTP service. The current app has student admission/phone fields but no dedicated student verification endpoint.

## Purpose

Allow a student or parent to enter an admission number and the phone number registered with the school. Return the student's name only when both values match the same eligible student record in the selected school.

Matching stored details confirms knowledge of those details; it does not prove the requester owns the phone. Use an OTP when phone possession must be verified, or before granting access to sensitive records or actions.

## Existing student fields

| Database field | Use |
| --- | --- |
| `public.students.id` | Stable student UUID introduced by migration 09 |
| `school_id` | Limits the lookup to the selected school |
| `admission_number` | Student admission number; unique per school after migration 09 |
| `phone` | Registered contact number; can be empty in existing data |
| `name` | Student name to return after successful verification |
| `status` | Eligible records should have `active` status |

Academic import payloads use `student_code`, which maps to the directory's `admission_number`. Do not confuse either with the UUID `id` or the student's roll number.

Use the authoritative Supabase record. A browser's cached student list must not decide whether verification succeeds.

## Student-facing flow

1. Establish the school connection using the app's existing connection flow, or use a school-specific portal URL whose backend maps to the correct project/school.
2. Show two required fields: **Admission Number** and **Registered Phone Number**.
3. Let the user submit with **Verify Student**. Do not perform lookups while typing.
4. Validate input shape, then send both values to a dedicated backend verification endpoint over HTTPS.
5. The backend resolves the allowed project/school, normalizes input, and checks both values against one active student record.
6. If verification succeeds, display **Student verified** and the student's name.
7. Otherwise display **Unable to verify these details. Check your admission number and registered phone number, or contact the school.**

Clear any previously displayed name immediately when either input or the school changes. Ignore responses from superseded requests so a slow response cannot display a name for old inputs. Disable duplicate submissions while a request is pending and permit retry after network errors.

The existing school connection PIN selects a Supabase project. It is not the student's admission number, an OTP, or proof of student identity. Do not expose a staff-only connection PIN in a public student portal; provide a separate school routing mechanism if that PIN is intended for staff.

## Normalization and matching

### Admission number

- Treat the value as text and trim surrounding whitespace.
- Preserve leading zeroes, separators, and internal characters used by the school. For example, `00123` must not become `123`.
- Do not automatically uppercase or remove punctuation unless the school's stored admission numbers use an explicitly agreed canonical format.
- Limit input length to the actual supported schema/business limit and reject control characters.
- Compare against `admission_number` inside the server-resolved school scope.

### Phone number

- Treat the value as text. Normalize with a maintained phone-number library using the school's configured country/region.
- Normalize stored and submitted values with the same rules, preferably into an E.164 companion field such as `phone_e164`.
- Formatting differences such as spaces or parentheses may be accepted through normalization. Do not compare only the final digits or assume every number has the same national length.
- If a legacy `phone` value contains several numbers, extensions, ambiguous country codes, or malformed data, resolve it through school-reviewed data cleanup. Do not silently choose a number.
- A missing or invalid registered number must fail verification; direct the user to the school to update it.

A parent phone may legitimately belong to several siblings. Match the admission number **and** phone together; phone alone is not a unique student identifier.

## Proposed backend contract

This is a new endpoint proposal; it is not the existing PIN configuration service and is not currently deployed by this repository.

```http
POST /api/students/verify
Content-Type: application/json
Cache-Control: no-store
```

```json
{
  "admissionNumber": "00123",
  "phoneNumber": "+919876543210"
}
```

The backend obtains the school from a trusted route/configuration or validated school session. If a school identifier is accepted from the client, resolve it against an explicit server allowlist and scope the lookup accordingly. Never accept an arbitrary Supabase URL or privileged key in this request.

Successful record match:

```json
{
  "success": true,
  "verificationMethod": "record_match",
  "student": {
    "name": "Example Student"
  }
}
```

Unsuccessful record match:

```json
{
  "success": false,
  "message": "Unable to verify these details. Check your admission number and registered phone number, or contact the school."
}
```

Use the same unsuccessful response for an unknown admission number, wrong phone number, inactive record, or missing registered number. Do not reveal which value matched. Invalid input can return HTTP 400, rate limits HTTP 429, and service failures a generic HTTP 503. A completed but unsuccessful match can return HTTP 200 with `success: false`; apply this contract consistently.

Return only `name` initially. Do not return the registered phone, address, parent details, UUID, complete student row, fee history, or other records just because the two submitted fields match. Use `Cache-Control: no-store` on responses and avoid personal data in URLs.

## Server-side implementation rules

Use a dedicated backend or Supabase Edge Function. Keep the existing authenticated Ledger student-directory policies intact. Do not add anonymous SELECT access to `public.students` to support this feature.

Conceptual lookup, after canonical phone data has been prepared:

```sql
-- Design illustration only: phone_e164 does not exist in the current migrations.
-- Use bound parameters, not interpolated SQL.
SELECT name
FROM public.students
WHERE school_id = $1
  AND admission_number = $2
  AND phone_e164 = $3
  AND status = 'active'
LIMIT 2;
```

Require exactly one eligible result; fail closed on unexpected duplicates. The existing unique `(school_id, admission_number)` constraint should prevent ambiguity in a correctly migrated database.

If the backend uses a privileged Supabase key, store it only in backend secrets and explicitly enforce school scope and eligibility there: privileged access can bypass RLS. A tightly scoped database function is another option, but do not expose an unrestricted public RPC that bypasses endpoint rate limiting. Grant database access only to the intended backend role and return a fixed minimal result.

Apply request throttling before database lookup, with limits across IP/device and school/admission combinations. Avoid permanent account lockouts that another person could trigger. Add escalating challenges or temporary cooldowns for repeated attempts. Never log full phone numbers, raw request bodies, PINs, or OTPs; use redacted operational events with bounded retention.

## Optional stronger verification using OTP

For proof of phone possession:

1. Match the submitted admission number and registered phone internally.
2. Respond with a generic message such as **If these details match our records, a code will be sent to the registered phone.** Do not return the name yet.
3. Send an OTP only to the canonical phone on the matched school record, never an unchecked destination supplied by the browser.
4. Bind the challenge to the school and student; enforce expiration, attempt limits, resend cooldowns, and single use. Do not store plaintext OTPs or log codes.
5. Return the student's name only after the OTP is verified.

If later screens require student-specific access, issue a short-lived, narrowly scoped server-verifiable session after the required verification level. An editable browser flag such as `verified: true` must not authorize further API calls. Do not grant a Ledger staff role to a student verification session.

## Database and implementation work still required

| Work | Current state / required action |
| --- | --- |
| Base fields | `migrations.sql` defines admission number, name, and phone |
| Student UUID, status, school uniqueness | Supplied by `09_student_fee_faculty_expense_indexing.sql` and its prerequisites |
| Canonical phone storage | New migration/data cleanup required if adding `phone_e164`; preserve the original contact text for review |
| Imports and edits | Update manual entry, CSV/workbook import, and other writers to maintain canonical phone values consistently |
| Backend lookup | New endpoint or Edge Function; absent today |
| Rate limits and routing | New server-side configuration and infrastructure |
| Student UI | New verification form, pending/error states and name display |
| OTP, if required | Separate provider integration, challenge storage and scoped session design |

Do not mass-normalize existing numbers under an assumed country without reviewing the school's data. Index design should follow the final lookup and dataset; the existing school/admission uniqueness already narrows a lookup to one student.

See [SUPABASE_NEW_PROJECT_SETUP.md](SUPABASE_NEW_PROJECT_SETUP.md) for database prerequisites and [SUPABASE_CONNECTION.md](SUPABASE_CONNECTION.md) for the current project connection mechanism.

## Acceptance checks

- Correct admission number and registered phone return the expected name; leading zeroes remain significant.
- A wrong phone, wrong admission number, inactive student, blank stored phone, and another school's record all produce the same unsuccessful match response without a name.
- Approved formatting variants normalize consistently; malformed or ambiguous phone data fails safely.
- Siblings sharing a phone resolve only through their individual admission numbers.
- Editing inputs, switching schools, or receiving out-of-order responses cannot leave an old name visible.
- Timeout, repeated clicks, rate limits and backend failures are handled without leaking student details.
- Browser requests cannot list students, bypass verification by querying Supabase directly, or access records using a changed school identifier.
- Responses expose only the approved fields; logs, URLs and caches do not retain sensitive verification inputs.
- If OTP is enabled, expired/reused codes, excessive attempts and resends fail; no name is returned before successful OTP verification.

Use synthetic student records for verification testing. This document defines the intended feature; implementation and end-to-end validation remain separate work.
