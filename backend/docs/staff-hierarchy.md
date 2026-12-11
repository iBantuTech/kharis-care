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
S8. The tree is at most 50 levels deep. A member's level is their priority, or their manager's priority + 1 for a carer, and it may not exceed 50. `add_member` and `reassign_member` fail with a clear message at the limit, and so do `reactivate_member` and `change_member_role` (safety nets: reactivation only moves a member up, and a role change only keeps or raises a member's level), so `my_team()` never cuts anyone off.
S9. A platform-staff login is never also a member of an agency, in either direction: a membership cannot be given to a login in `private.platform_staff` ("A platform staff login cannot be a member of an agency"), and a login with any membership, deactivated included, cannot be made platform staff ("A member of an agency cannot be made platform staff"). Enforced at once (not at commit) by a trigger on each side, which first takes a lock on the login so the two cannot both pass. Why: such a login would otherwise see that agency's staff, audit events and clients as a member (Task 8, approved by the user on 2026-12-11).

## Who can ADD a member (through `public.add_member`, never by a direct insert)

| Actor role         | May add                                                           |
| ------------------ | ----------------------------------------------------------------- |
| carer              | nobody                                                            |
| coordinator        | carer                                                             |
| registered_manager | coordinator, carer                                                |
| admin              | admin (always below them), registered_manager, coordinator, carer |

The new member is managed by the actor, gets priority actor + 1 (NULL for a carer), and starts `active`. A name is required (rotas need one). Nobody can add their own role or a higher one, except an admin adding an admin below them.

## Who can CHANGE a member (rename, deactivate, reactivate: Task 2; reassign: Task 3; role changes: Task 4)

- Only an ancestor can change a member. Never the member themselves, except to change their own name. Nobody can change the owner, except the owner renaming themselves.
- Renaming (`rename_member`): an ancestor may rename a member of any status; an active member of any role may rename themselves. A deactivated person cannot rename themselves. A carer renaming themselves never takes the agency lock. A name is required.
- Unknown targets: a member or a new manager who does not exist, is in another agency, or (for a member) is not below the actor gets the same error ("You cannot change this member"), so nobody can find out whether a member exists.
- Changing a role (`change_member_role`, Task 4, decided by the user on 2026-12-10): active admins and managers strictly above a member change the member's role.
  - The member must be active or invited. A deactivated member must be reactivated first. Nobody changes their own role or the owner's.
  - The new role must differ from the current one, must be one the actor may add (table above), and the actor must outrank the member's current role (an admin may change an admin below them).
  - Coordinators can never change a role: everyone below them is a carer, and they may add only carers. They get a clear message.
  - **Promotion:** if the member's current manager can manage the new role, the member stays. Otherwise they move to the **nearest active person above them who can manage the new role** (always the actor or someone below the actor), not straight to the actor. Their own reports move with them. Example: owner A promotes a carer under coordinator C1 (under manager B) to coordinator. C1 cannot manage a coordinator, so the carer moves under B.
  - **Demotion:** the member stays where they are. Their direct reports whom the new role can no longer manage, whatever their status, move up with their own teams to the **nearest active person above the member** (normally their manager). Reports the new role can still manage stay. Example: a manager demoted to coordinator keeps their carers, and their coordinators move up.
  - Priorities follow the new position (carers NULL, everyone else manager + 1) and are recomputed for every moved team.
- Deactivating a member moves ALL their reports, whatever their status, up to the nearest active person above the deactivated member (normally their own manager). The deactivated member keeps their own manager and priority for history. Nobody can deactivate themselves, and the owner cannot be deactivated through the API. Reactivating attaches them to the nearest active ancestor; their old reports are not moved back.
- Clients (Task 6, decided by the user on 2026-12-10): deactivating a member, or demoting them to carer, also moves the clients they are responsible for to the same person who receives their reports, with one `client.responsible_changed` event per client. Promotions, other demotions, reassigning and reactivating leave a member's clients with them. Details in [clients.md](clients.md).
- Guarantee: these functions never put anyone under a deactivated manager. Reports moved by a deactivation, and a reactivated member, always end up under an active manager. They do not repair links that already exist: the privileged path and `contain_agency` can leave a member under a deactivated manager, and a deactivated member keeps their own recorded manager, who may already be deactivated after a privileged change. `reactivate_member` copes with such links by walking up to the nearest active ancestor. A promoted member who stays where they are keeps their existing manager, even if a privileged change left that manager deactivated; the function does not repair that link.
- Reassigning (`reassign_member`): active staff strictly above a member move them under a new manager. The member's reports move with them, and priorities for the whole moved team are recomputed.
  - The member must be active or invited. A deactivated member must be reactivated first. Nobody moves themselves or the owner.
  - The new manager must:
    - be in the same agency;
    - be the actor or below the actor ("That person is not in your branch");
    - be active;
    - not be the member;
    - not be inside the member's own team, which would make a loop;
    - satisfy S4 ("That person cannot manage someone of this role");
    - not already be the member's manager.
  - **Stricter than S4 for reassign:** an admin may be moved under another admin only if the new manager's priority number is lower than the member's current one. Decided by the user on 2026-12-10 (Task 3). It applies to reassign only, not to the structure check.
  - S8 applies: if the deepest person in the moved team would pass level 50, the move is refused.
- After any move, priorities for the moved subtree are recomputed top-down (manager + 1).
- Role, status, `managed_by` and `priority` are NEVER changed by a direct column update from the app. Only these functions change them.

## Visibility

- Staff directory (names, roles, status) stays agency-wide for coordinator and above; a carer sees only their own row. This is the existing `memberships_read` policy. Do not narrow it: cover for a sick carer and the "nobody forgotten" dashboard need the whole agency.
- The TREE decides who can change whom and who sees the audit and activity views. `public.my_team()` returns the caller and everyone beneath them (siblings and other branches are invisible). The audit log uses the same tree: you see events by yourself and anyone beneath you (`private.my_team_ids()`), and events with no actor only if you are an admin. Details in [audit-events.md](audit-events.md).

## Operator and fencing

- The privileged path (service role, SQL editor, migrations) can repair anything, but the structure rules (S1 to S9) still apply to it.
- An operator editing the staff tree by hand (managed_by, role, status or priority) takes the agency lock first, in the same transaction: `select pg_advisory_xact_lock(hashtextextended('<agency uuid>'::uuid::text, 0));` (the `::uuid::text` writes the id the same way the functions do, so both use the same lock). Member changes hold that lock while they check who may act and choose who receives a team, so a repair then waits for them instead of changing the chain mid-way.
- The locked chain (Task 3): every member-change function takes its authority decisions from `private.lock_chain`. It walks up from the member to the owner, locking each row `FOR SHARE` as it goes, so it reads the latest committed version of each row.
  - Which decisions: is the actor above the target, who receives a team (or, for a role change, the promoted member or the demoted member's reports), and (for reassign) is the new manager in the actor's branch and outside the member's team.
  - Effect on operators: the row locks protect the rows the decision rests on. An operator's edit to one of them either commits before the walk reads it (and is seen) or waits until the member change finishes, so the chain cannot change between the check and the write. They do not replace the agency lock: without it, an operator's edit and a member change can deadlock, and Postgres then cancels one of the two transactions (nothing is half-done, but it must be run again). Operators still take the agency lock first.
  - Reassign locks the member's chain first, then the new manager's.
  - What it does not cover: rows below the moved member (their priorities and the depth count) are read without locks. The structure check at commit is the safety net there.
- `private.create_owner(agency_id, user_id, full_name)` creates an agency's owner. It is for operators and tests only (granted to `service_role`, not to `authenticated`).
- Everything a signed-in user changes goes through a function that takes the agency lock first (only active staff take it), then re-reads the actor fresh. See `CLAUDE.md`.
- `private.contain_agency` still deactivates everyone, including the owner, and still requires READ COMMITTED.
