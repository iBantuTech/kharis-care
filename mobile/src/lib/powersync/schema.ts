// The tables in the phone's local SQLite database.
//
// - sync_probe: the THROWAWAY table that proves sync (Task 9, dropped after
//   G1). PowerSync keeps it in sync. Its columns match public.sync_probe on
//   the server (see backend/docs/sync-probe.md).
// - held_notes: copies of rejected notes, on this phone only (Task 13b).
// - visits, visit_events, carer_client_details: the carer's visits, the
//   check-ins and check-outs they wrote, and the clients they visit
//   (Task 17). The columns are exactly those the sync streams send: see
//   backend/docs/visits.md and backend/powersync/sync-rules.yaml.
// - pending_events, held_events, last_seen_near: on this phone only
//   (Task 17). See mobile/docs/visit-screens.md.
// - visit_tasks, visit_task_results, visit_notes: the tasks of the carer's
//   visits, and the answers and notes they wrote (Task 18c). The columns are
//   exactly those the streams send: see backend/docs/care-tasks.md and
//   backend/docs/visit-notes.md.
// - held_task_results, held_visit_notes, note_drafts: on this phone only
//   (Task 18c). See mobile/docs/tasks-and-notes.md.
//
// PowerSync stores uuids and timestamps as text, and adds the "id" column
// itself, so id is not declared here.

import { column, Schema, Table } from '@powersync/react-native';

const sync_probe = new Table({
  // The writer's agency and membership (cached at sign-in by identity.ts).
  agency_id: column.text,
  membership_id: column.text,
  // 1 to 200 characters, not blank (the server enforces this).
  note: column.text,
  // An earlier row this one corrects. Always empty in the probe.
  corrects: column.text,
  // When the phone made the note (ISO time).
  device_created_at: column.text,
  // When the server stored it. Never set on the phone: it arrives through
  // sync, so it is empty while the note is waiting to upload.
  created_at: column.text,
});

// Rejected notes, on THIS PHONE ONLY (Task 13b). localOnly: PowerSync never
// uploads or downloads this table, and it never enters the upload queue.
// The connector writes a copy here BEFORE a refused note leaves the queue,
// so a note is never dropped. See mobile/docs/held-notes.md.
// The id is the note's own id, the same as in sync_probe.
const held_notes = new Table(
  {
    // The signed-in user whose note it is. Every read filters by it.
    user_id: column.text,
    // The note as the carer wrote it.
    note: column.text,
    corrects: column.text,
    device_created_at: column.text,
    // 'held': the server has it on the shelf.
    // 'not_sent': the only copy is on this phone. Never clear it.
    state: column.text,
    // The server's reason code, or 'not_sent'.
    reason_code: column.text,
    // When this phone last wrote the copy (ISO time).
    updated_at: column.text,
  },
  { localOnly: true },
);

// The plan: who, when, and whether it was cancelled. The phone never writes
// here. How far a visit has got comes from its events, never from a column.
const visits = new Table({
  agency_id: column.text,
  client_id: column.text,
  assigned_member_id: column.text,
  planned_start: column.text,
  planned_end: column.text,
  // Set when the visit was cancelled. The reason is not sent to phones.
  cancelled_at: column.text,
});

// Check-ins and check-outs. The phone adds a row once and never edits it.
// An accepted late entry may belong to a visit that is not on this phone.
// trackMetadata (Task 18c): the three extras (install id, why no location,
// faked or not) ride with the new row in PowerSync's upload queue, set through
// the _metadata column at insert. They are never a column here and never
// shown. See lib/visits/location-reason.ts.
const visit_events = new Table(
  {
    agency_id: column.text,
    visit_id: column.text,
    // The author: the member whose phone made it.
    membership_id: column.text,
    // 'check_in' or 'check_out'.
    kind: column.text,
    // When the carer tapped, by the phone's clock (ISO time).
    occurred_at: column.text,
    // When the server got it. Never set on the phone: while it is empty, the
    // server's copy has not arrived.
    received_at: column.text,
    // Numbers, but they arrive as text. Empty when there was no location.
    latitude: column.text,
    longitude: column.text,
    accuracy_m: column.text,
    // 0 or 1. 1 exactly when there is no location.
    location_unavailable: column.integer,
    // 0 or 1. 1 when someone above the author filed it from the held shelf.
    late_entry: column.integer,
  },
  { trackMetadata: true },
);

// The 11 approved client columns (the id is the client's id). Personal data:
// never put any of it in a log or an error report.
const carer_client_details = new Table({
  agency_id: column.text,
  display_name: column.text,
  preferred_name: column.text,
  date_of_birth: column.text,
  address_line1: column.text,
  address_line2: column.text,
  town: column.text,
  postcode: column.text,
  // Numbers, but they arrive as text.
  latitude: column.text,
  longitude: column.text,
});

// A tap on Check in or Check out that is still waiting for its location, on
// THIS PHONE ONLY. Written at the tap, so a closed app loses nothing. When
// the wait ends, the row becomes a visit_events row with the same id, in one
// transaction: never lost, never two events.
const pending_events = new Table(
  {
    // The signed-in user who tapped.
    user_id: column.text,
    agency_id: column.text,
    membership_id: column.text,
    visit_id: column.text,
    kind: column.text,
    // The moment of the tap (ISO time). It never changes afterwards.
    occurred_at: column.text,
  },
  { localOnly: true },
);

// Rejected check-ins and check-outs, on THIS PHONE ONLY: the same rule as
// held_notes. Written BEFORE a refused event leaves the upload queue. The id
// is the event's own id.
const held_events = new Table(
  {
    // The signed-in user whose event it is. Every read filters by it.
    user_id: column.text,
    agency_id: column.text,
    membership_id: column.text,
    visit_id: column.text,
    kind: column.text,
    occurred_at: column.text,
    // The location only for 'not_sent', where this phone has the only copy.
    // For 'held' the four are empty: the server has the event.
    latitude: column.text,
    longitude: column.text,
    accuracy_m: column.text,
    location_unavailable: column.integer,
    // 'held' or 'not_sent', as in held_notes.
    state: column.text,
    // The server's reason code, or 'not_sent'.
    reason_code: column.text,
    // When this phone last wrote the copy (ISO time).
    updated_at: column.text,
  },
  { localOnly: true },
);

// When the phone was last near the client during a visit, on THIS PHONE ONLY.
// The id is the visit's id. A time only, never a position. Kept for Phase 2;
// nothing uploads it.
const last_seen_near = new Table(
  {
    user_id: column.text,
    seen_at: column.text,
  },
  { localOnly: true },
);

// --- Tasks, answers and notes (Task 18c) ------------------------------------

// The planned tasks of the carer's visits. The phone never writes here. A task
// can arrive after the check-in, and can be withdrawn while the visit is open.
// The label is free text about care: never log it.
const visit_tasks = new Table({
  agency_id: column.text,
  visit_id: column.text,
  label: column.text,
  // A care area code: see lib/visits/task-rules.ts.
  area: column.text,
  // The order on the list. May arrive as a number or as text.
  sort_order: column.integer,
  created_at: column.text,
  // Set when a manager took it off the visit. Empty while it stands.
  withdrawn_at: column.text,
});

// The carer's answers: done or not done, and why. Codes only, never words.
// The phone adds a row once and never edits it; a change is a new row that
// corrects the old one. An accepted late entry may belong to a visit or task
// that is not on this phone.
const visit_task_results = new Table({
  agency_id: column.text,
  visit_id: column.text,
  visit_task_id: column.text,
  // The author.
  membership_id: column.text,
  // 'done' or 'not_done'.
  outcome: column.text,
  // A reason code when not done. Empty when done.
  reason: column.text,
  // The earlier answer this one replaces. Empty otherwise.
  corrects: column.text,
  // When the carer answered, by the phone's clock (ISO time).
  occurred_at: column.text,
  // When the server got it. Empty while the server's copy has not arrived.
  received_at: column.text,
  // 0 or 1. 1 when someone above the author filed it from the held shelf.
  late_entry: column.integer,
});

// The carer's notes. Added once, never edited; a correction is a new note.
// The words are about a client: never log them.
const visit_notes = new Table({
  agency_id: column.text,
  visit_id: column.text,
  membership_id: column.text,
  // At most 1,500 characters and 3,000 bytes as sent (note-rules.ts).
  body: column.text,
  corrects: column.text,
  occurred_at: column.text,
  received_at: column.text,
  late_entry: column.integer,
});

// Rejected answers, on THIS PHONE ONLY: the same rule as held_events. Written
// BEFORE a refused answer leaves the upload queue. The id is the answer's id.
const held_task_results = new Table(
  {
    // The signed-in user whose answer it is. Every read filters by it.
    user_id: column.text,
    agency_id: column.text,
    membership_id: column.text,
    visit_id: column.text,
    visit_task_id: column.text,
    outcome: column.text,
    reason: column.text,
    corrects: column.text,
    occurred_at: column.text,
    // 'held' or 'not_sent', as in held_notes.
    state: column.text,
    // The server's reason code, or 'not_sent'.
    reason_code: column.text,
    // When this phone last wrote the copy (ISO time).
    updated_at: column.text,
  },
  { localOnly: true },
);

// Rejected notes, on THIS PHONE ONLY: the same rule. The words are kept, so
// the carer sees what was rejected (the server may hold the note without
// them). The id is the note's id.
const held_visit_notes = new Table(
  {
    user_id: column.text,
    agency_id: column.text,
    membership_id: column.text,
    visit_id: column.text,
    body: column.text,
    corrects: column.text,
    occurred_at: column.text,
    state: column.text,
    reason_code: column.text,
    updated_at: column.text,
  },
  { localOnly: true },
);

// A note being typed, on THIS PHONE ONLY, saved as it is typed (G1 condition
// C3), so it survives a closed app or a flat battery. One per user and visit.
// Removed in the same step that saves the note. Not a record: it never
// uploads. Sign-out asks before deleting it.
const note_drafts = new Table(
  {
    user_id: column.text,
    visit_id: column.text,
    // The note being corrected. Empty for a new note.
    corrects: column.text,
    body: column.text,
    // When this phone last saved it (ISO time).
    updated_at: column.text,
  },
  { localOnly: true },
);

export const AppSchema = new Schema({
  sync_probe,
  held_notes,
  visits,
  visit_events,
  carer_client_details,
  pending_events,
  held_events,
  last_seen_near,
  visit_tasks,
  visit_task_results,
  visit_notes,
  held_task_results,
  held_visit_notes,
  note_drafts,
});

export type Database = (typeof AppSchema)['types'];
export type SyncProbeRow = Database['sync_probe'];
export type HeldNoteRow = Database['held_notes'];
export type VisitRow = Database['visits'];
export type VisitEventRow = Database['visit_events'];
export type ClientDetailsRow = Database['carer_client_details'];
export type PendingEventRow = Database['pending_events'];
export type HeldEventRow = Database['held_events'];
export type LastSeenNearRow = Database['last_seen_near'];
export type VisitTaskRow = Database['visit_tasks'];
export type TaskResultRow = Database['visit_task_results'];
export type VisitNoteRow = Database['visit_notes'];
export type HeldTaskResultRow = Database['held_task_results'];
export type HeldVisitNoteRow = Database['held_visit_notes'];
export type NoteDraftRow = Database['note_drafts'];
