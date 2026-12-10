# Staff hierarchy: who can manage whom

Status: decided by the user and the planner on 2026-12-07. This is the source of truth. Do not change a rule here without the user's agreement.

## Why

Every agency has a chain of authority. Whoever adds a person becomes that person's manager. A person can only manage people below them in their own chain. Because authority only ever points one way, two admins can never edit each other at the same time, and every staff action has a clear owner.

## Vocabulary

- Roles, highest to lowest: `admin` > `registered_manager` > `coordinator` > `carer`. (The people say "manager" for `registered_manager`.)
- Tree: every membership has `managed_by` (its parent membership). The owner is the root.
- Owner: the one admin per agency with `managed_by` null and `priority` 1.
- Priority: an integer, SYSTEM-MAINTAINED, never typed in by a user. It equals the depth in the tree: owner 1, owner's direct reports 2, and so on. Carers have priority NULL. A lower number is a higher rank. Compare priorities only through one helper that treats NULL as the lowest rank (2147483647), never with a raw `<` on a nullable column.
- Ancestor: anyone above you in your own chain, at any depth, counting through deactivated people.
- Active staff: an active membership whose role is not `carer`.

## Structure rules (data integrity; always enforced, including on the privileged path)

S1. `managed_by` points to a membership in the SAME agency (composite foreign key on `(agency_id, managed_by)`).
S2. At most one owner per agency, and every member's chain ends at it. `managed_by` is null if and only if the member is the owner (role `admin`, priority 1). One owner per agency (unique partial index).
S3. Every non-owner has a manager. The manager is never a carer.
S4. The manager must outrank the member: the manager's role is strictly higher than the member's role, OR both are `admin` (an admin may manage an admin below them).
S5. Priority: carers NULL; everyone else `manager.priority + 1`.
S6. No cycles. S4 and S5 together make cycles impossible because priority strictly increases going down. Prove it with a test.
S7. A rule that must hold across rows (S3 to S5) is enforced with a DEFERRABLE `INITIALLY DEFERRED` constraint trigger, so a later task can rewrite a whole subtree in one transaction.
S8. The tree is at most 50 levels deep. A member's level is their priority, or their manager's priority + 1 for a carer, and it may not exceed 50. `add_member` (and, in Task 3, reassign) fails with a clear message at the limit, and so does `reactivate_member` (a safety net: reactivation only moves a member up), so `my_team()` never cuts anyone off.

## Who can ADD a member (through `public.add_member`, never by a direct insert)

| Actor role         | May add                                                           |
| ------------------ | ----------------------------------------------------------------- |
| carer              | nobody                                                            |
| coordinator        | carer                                                             |
| registered_manager | coordinator, carer                                                |
| admin              | admin (always below them), registered_manager, coordinator, carer |

The new member is managed by the actor, gets priority actor + 1 (NULL for a carer), and starts `active`. A name is required (rotas need one). Nobody can add their own role or a higher one, except an admin adding an admin below them.

## Who can CHANGE a member (rename, deactivate, reactivate: Task 2; role changes and reassign: Task 3)

- Only an ancestor can change a member. Never the member themselves, except to change their own name. Nobody can change the owner, except the owner renaming themselves.
- Renaming (`rename_member`): an ancestor may rename a member of any status; an active member of any role may rename themselves. A deactivated person cannot rename themselves. A carer renaming themselves never takes the agency lock. A name is required.
- Unknown targets: a member who does not exist, is in another agency, or is not below the actor gets the same error ("You cannot change this member"), so nobody can find out whether a member exists.
- A role change is allowed only if the new role is one the actor may add (table above) and the actor outranks the member's current role.
- Promotion or demotion re-attaches people so S3 to S5 keep holding: a promoted member whose current manager no longer outranks them moves to the actor; the reports of a demoted member who no longer outrank them move up to the demoted member's manager.
- Deactivating a member moves ALL their reports, whatever their status, up to the nearest active person above the deactivated member (normally their own manager). The deactivated member keeps their own manager and priority for history. Nobody can deactivate themselves, and the owner cannot be deactivated through the API. Reactivating attaches them to the nearest active ancestor; their old reports are not moved back.
- Guarantee: these functions never put anyone under a deactivated manager. Reports moved by a deactivation, and a reactivated member, always end up under an active manager. They do not repair links that already exist: the privileged path and `contain_agency` can leave a member under a deactivated manager, and a deactivated member keeps their own recorded manager, who may already be deactivated after a privileged change. `reactivate_member` copes with such links by walking up to the nearest active ancestor.
- Reassigning moves a member to a new manager the actor also sits above, who satisfies S4, and who is not inside the member's own subtree.
- After any move, priorities for the moved subtree are recomputed top-down (manager + 1).
- Role, status, `managed_by` and `priority` are NEVER changed by a direct column update from the app. Only these functions change them.

## Visibility

- Staff directory (names, roles, status) stays agency-wide for coordinator and above; a carer sees only their own row. This is the existing `memberships_read` policy. Do not narrow it: cover for a sick carer and the "nobody forgotten" dashboard need the whole agency.
- The TREE decides who can change whom and who sees the audit and activity views. `public.my_team()` returns the caller and everyone beneath them (siblings and other branches are invisible). Later audit views build on it.

## Operator and fencing

- The privileged path (service role, SQL editor, migrations) can repair anything, but S1 to S7 still apply to it.
- An operator editing the staff tree by hand (managed_by, role, status or priority) takes the agency lock first, in the same transaction: `select pg_advisory_xact_lock(hashtextextended('<agency uuid>'::uuid::text, 0));` (the `::uuid::text` writes the id the same way the functions do, so both use the same lock).. Member changes hold that lock while they check who may act and choose who receives a team, so a repair then waits for them instead of changing the chain mid-way. Nothing enforces this yet; Task 3 is to lock the chain in code.
- `private.create_owner(agency_id, user_id, full_name)` creates an agency's owner. It is for operators and tests only (granted to `service_role`, not to `authenticated`).
- Everything a signed-in user changes goes through a function that takes the agency lock first (only active staff take it), then re-reads the actor fresh. See `CLAUDE.md`.
- `private.contain_agency` still deactivates everyone, including the owner, and still requires READ COMMITTED.
