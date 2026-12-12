// The phone's local SQLite tables that PowerSync keeps in sync.
//
// For Task 9 there is only sync_probe, the THROWAWAY table that proves sync
// (dropped after G1). Its columns match public.sync_probe on the server
// (see backend/docs/sync-probe.md). PowerSync stores uuids and timestamps as
// text, and adds the "id" column itself, so id is not declared here.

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

export const AppSchema = new Schema({ sync_probe });

export type Database = (typeof AppSchema)['types'];
export type SyncProbeRow = Database['sync_probe'];
