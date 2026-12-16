// The tables in the phone's local SQLite database.
//
// - sync_probe: the THROWAWAY table that proves sync (Task 9, dropped after
//   G1). PowerSync keeps it in sync. Its columns match public.sync_probe on
//   the server (see backend/docs/sync-probe.md).
// - held_notes: copies of rejected notes, on this phone only (Task 13b).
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

export const AppSchema = new Schema({ sync_probe, held_notes });

export type Database = (typeof AppSchema)['types'];
export type SyncProbeRow = Database['sync_probe'];
export type HeldNoteRow = Database['held_notes'];
