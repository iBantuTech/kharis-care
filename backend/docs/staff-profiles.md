# Staff profiles: what we store about staff, and who can see and change it

Status: designed by the user and the planner. The table was approved by the user on 2026-12-10 (Task 7); the owner exception, trimming of phone numbers, active-only targets and "no empty rows" were decided by the user on 2026-12-11. This is the source of truth for staff profile rules. Do not change a rule here without the user's agreement.

Built in migration 14 (`staff_profiles`: the table) and migration 15 (`staff_profile_functions`: the functions).

## Purpose

The few working details an agency needs about each staff member: a phone number to reach them, the hours they are contracted for, and the weekly hours at which the system should **warn**. Nothing here ever blocks a carer recording or delivering care.

## The table `public.staff_profiles`

One row per member at most. The row is created the first time something is set. **No row means nothing has been recorded yet.**

| Column | Why it exists |
|---|---|
| `membership_id` | The member this profile belongs to. Primary key, so one profile per member. It can never be changed, on any path: the audit history identifies the profile by it. |
| `agency_id` | The tenant wall. Every read filters on it. An agency with profiles cannot be deleted. |
| `phone` | A contact number. Optional. |
| `contracted_hours_per_week` | The hours in the member's contract. Optional. |
| `weekly_hour_limit` | The weekly hours at which the system warns. Optional; empty means "use the agency default", which comes in a later task. |
| `created_at`, `updated_at` | Housekeeping; `updated_at` is kept by a trigger. |

The pair (`agency_id`, `membership_id`) must match a membership of the same agency, so a profile can never sit in one agency for a member of another.

## Rules

- **Phone.** A blank or empty value clears it. Spaces at either end are trimmed before saving. Otherwise 7 to 20 characters of digits, spaces, `+`, `(`, `)` and `-`, with at least 7 digits. No UK-only format: staff may have non-UK numbers.
- **Contracted hours.** 0 to 168 (zero for zero-hours contracts), one decimal place.
- **Weekly hour limit.** More than 0 and at most 168, one decimal place. It is **not** tied to the contracted hours: the agency may choose any limit.
- Hours are compared as stored (one decimal place), so 20.04 sent again over a stored 20.0 is not a change.
- **The limit only ever warns.** It never stops a carer recording or delivering care (the warning itself comes in a later task).

## Who can see profiles

- An active **coordinator, manager or admin** (the owner included) sees **all** of the agency's profiles, across every branch, for the same reason as the staff directory: cover and "nobody forgotten" need the whole agency.
- **Every active member**, carers included, sees **their own** profile.
- Deactivated members, other agencies, platform staff and `anon` see nothing. (A platform-staff login that also holds an agency membership would see as that member; that gap is in the planned cleanup task.)

## Who can change profiles

Signed-in users change profiles only through two functions. Nobody can insert, update or delete the table directly through the API.

- `update_staff_phone(member, phone)`:
  - **Yourself**, whatever your role, carers included.
  - **Someone strictly below you** in the staff tree.
  - A carer changing their own phone never takes the agency lock (the same as a carer renaming themselves).
- `update_staff_hours(member, contracted hours, limit)`:
  - An active **manager or admin** sets the hours of someone **strictly below them** in the staff tree. Both values are replaced together; empty clears.
  - **Coordinators and carers never set hours**, not even for their own carers ("Your role cannot set hours").
  - **Nobody sets their own hours, except the owner** ("You cannot set your own hours"). Decided by the user on 2026-12-11: nobody in the agency is above the owner, so no second person could check their hours anyway; making it an operator job would only add friction. The audit event shows a self-set because its actor and subject are the same.
- **The member being changed must be active.** A deactivated member's profile cannot be edited ("This member is not active"). An invited member cannot be edited yet either (decided by the user on 2026-12-11).
- An unknown member, another agency's member and anyone outside your branch all get the same error, "You cannot change this member", so nobody can tell whether a member exists.
- A call that changes nothing changes no row and writes no event. Clearing something that was never recorded creates no row.
- Every function follows the write-fencing pattern in `CLAUDE.md` and writes one audit event in the same transaction. Refused calls write none.

### Messages

| Situation | Message |
|---|---|
| Not signed in | You must be signed in to change a member |
| No membership | You are not a member of an agency |
| Caller deactivated (before or during the call) | Your access changed while this request was running |
| Unknown, other agency, or not below you | You cannot change this member |
| Member not active | This member is not active |
| Bad phone | A phone number must be 7 to 20 characters of digits, spaces, +, ( ) and -, with at least 7 digits |
| Coordinator or carer setting hours | Your role cannot set hours |
| Setting your own hours (not the owner) | You cannot set your own hours |
| Bad contracted hours | Contracted hours must be between 0 and 168 |
| Bad limit | The weekly hour limit must be more than 0 and at most 168 |

## Leaving, role changes and deletion

- A deactivated member's profile **stays** (history). It cannot be edited, and the people who could read it still can.
- Role changes, reassigning and reactivating leave the profile as it is. No existing member function was changed for this task.
- **No function deletes a profile**, and there is no delete grant. A profile would only go if its membership row were deleted, which nothing in the app does (and the link refuses it while a profile exists).

## Audit events

`staff_profile.phone_updated` (details `by_self`, `cleared`) and `staff_profile.hours_updated` (details `fields`: the changed column codes). Subject type `staff_profile`, subject id the member's membership id. **Never the phone number or the hours.** Details in [audit-events.md](audit-events.md).

## Protection

- Row-level security is on, with one read policy (`staff_profiles_read`).
- `authenticated` may only select (column grants). `anon` has nothing.
- The service role keeps select, insert and update for operator repairs, but cannot delete or truncate (the same pattern as `clients`).
- The member never changes: `staff_profiles_membership_id_immutable` refuses it on every path, the service role and the SQL editor included ("A staff profile's member cannot be changed").
- The check rules on phone and hours stay as the safety net under the functions' own messages.
- **Operators editing profiles by hand** (a repair in the SQL editor) do it in one transaction, in this order:
  1. Take the agency lock: `select pg_advisory_xact_lock(hashtextextended('<agency uuid>'::uuid::text, 0));`
  2. Lock and read the profile: `select * from public.staff_profiles where membership_id = '<membership id>' for update;`. Decide the repair from **this** read, never from an earlier one. A carer changing their own phone does not take the agency lock, but does lock this row, so they wait until you commit.
  3. If there is no row and one is needed: `insert into public.staff_profiles (membership_id, agency_id) values ('<membership id>', '<agency uuid>') on conflict (membership_id) do nothing;`, then repeat step 2. Someone may have created the row at the same moment.
  4. Make the change, then `commit;`.

  Hand edits write no audit event (the same as other operator repairs).

## Personal data and erasure

A staff member's phone number and hours are personal data. **A future staff-erasure procedure must cover this table.** It is not built yet. Whether staff data may be erased, and when, is for the agency's data-protection adviser; this is general information, not legal advice. The audit log holds only ids and codes for these actions, so nothing in it would need erasing.

## Not built yet

National Insurance number and government ID (waiting for the week-5 encryption decision), pay rates and overtime, leave and time off, hour-limit warnings and any count of hours worked, the agency-wide default limit, staff erasure, editing invited members, bulk updates. Each comes in its own task.

## Tests

- `staff_profiles_test.sql` (40): the table's protection (the permanent member link included), every row check, `updated_at`, and who sees what.
- `staff_profile_functions_test.sql` (57): both functions, who may change whom, the owner exception, every refusal and its message, no event on unchanged or refused calls, the deactivated member's profile, the event keys (no digits in any event), and the grants.
