// How far the syncing has got, and signing out (Task 17), for the real
// screens. The rules are those of the notes screen, now for every kind of
// record (mobile/docs/held-notes.md):
// - signing out is blocked while anything exists only on this phone;
// - rejected records the server holds do not block it;
// - a note being typed (a draft) never blocks it, but the user is asked
//   before it is deleted (Task 18c, the owner's decision, 2026-12-22).
// Nothing here is logged.

import { useQuery, useStatus } from '@powersync/react-native';
import { useEffect, useState } from 'react';
import { Alert, Text, View } from 'react-native';

import type { Identity } from '@/lib/identity';
import {
  draftCount,
  prepareSignOut,
  startSync,
  waitingUploadCount,
} from '@/lib/powersync/database';
import { supabase } from '@/lib/supabase';
import { clockTime } from '@/lib/visits/format';

import { Button, layout, Notice, useColors } from './ui';

// Changes whenever a record is added, arrives, or is rejected.
const COUNTS_SQL = `
  SELECT (SELECT count(*) FROM visit_events) + (SELECT count(*) FROM pending_events)
           + (SELECT count(*) FROM sync_probe) + (SELECT count(*) FROM visit_task_results)
           + (SELECT count(*) FROM visit_notes) + (SELECT count(*) FROM note_drafts) AS records,
         (SELECT count(*) FROM held_events WHERE user_id = ?1)
           + (SELECT count(*) FROM held_notes WHERE user_id = ?1)
           + (SELECT count(*) FROM held_task_results WHERE user_id = ?1)
           + (SELECT count(*) FROM held_visit_notes WHERE user_id = ?1) AS rejected,
         (SELECT count(*) FROM held_events WHERE state = 'not_sent')
           + (SELECT count(*) FROM held_notes WHERE state = 'not_sent')
           + (SELECT count(*) FROM held_task_results WHERE state = 'not_sent')
           + (SELECT count(*) FROM held_visit_notes WHERE state = 'not_sent') AS not_sent`;

type Counts = { records: number; rejected: number; not_sent: number };

const records = (count: number) => `${count} ${count === 1 ? 'record' : 'records'}`;

function useSyncCounts(identity: Identity | null) {
  const status = useStatus();
  const { data } = useQuery<Counts>(COUNTS_SQL, [identity?.userId ?? '']);
  // null until the first count is known: signing out is blocked until then.
  const [waiting, setWaiting] = useState<number | null>(null);

  // The upload queue does not announce its changes: see use-visits.ts.
  useEffect(() => {
    let current = true;
    waitingUploadCount().then(
      (count) => {
        if (current) setWaiting(count);
      },
      () => {
        if (current) setWaiting(null);
      },
    );
    return () => {
      current = false;
    };
  }, [status, data]);

  return { status, waiting, rejected: data[0]?.rejected ?? 0, notSent: data[0]?.not_sent ?? 0 };
}

export function SyncStatus({ identity }: { identity: Identity | null }) {
  const colors = useColors();
  const { status, waiting, rejected } = useSyncCounts(identity);

  // Offline is a normal state, not an error.
  const connection = status.connected ? 'Online' : status.connecting ? 'Connecting…' : 'Offline';
  const uploads =
    waiting === null
      ? 'Checking uploads…'
      : waiting > 0
        ? `${records(waiting)} waiting to upload`
        : 'Nothing waiting to upload';
  const lastSync = status.lastSyncedAt
    ? `Last synced at ${clockTime(status.lastSyncedAt.getTime())}`
    : 'Not synced yet';

  return (
    <View style={[layout.box, { borderColor: colors.border }]}>
      <Text style={[layout.small, { color: colors.text }]}>
        {connection}. {uploads}.
      </Text>
      {rejected > 0 ? (
        <Text style={[layout.small, { color: colors.text }]}>
          {records(rejected)} rejected. Not lost: the reason is shown with each one.
        </Text>
      ) : null}
      <Text style={[layout.small, { color: colors.muted }]}>{lastSync}</Text>
    </View>
  );
}

const NOT_SENT_BLOCKS_SIGN_OUT =
  'You cannot sign out yet. A record that could not be sent is only on this phone. ' +
  'Please tell your manager.';

export function SignOut({ identity }: { identity: Identity | null }) {
  const { waiting, notSent } = useSyncCounts(identity);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);

  // Asks first when a note is being typed that was never saved.
  async function signOut() {
    if (busy) return;
    setProblem(null);
    const drafts = await draftCount().catch(() => 0);
    if (drafts === 0) return void doSignOut(false);
    Alert.alert(
      'Sign out',
      drafts === 1
        ? 'You have a note you have not saved. Delete it and sign out?'
        : `You have ${drafts} notes you have not saved. Delete them and sign out?`,
      [
        { text: 'Go back', style: 'cancel' },
        { text: 'Delete and sign out', style: 'destructive', onPress: () => void doSignOut(true) },
      ],
    );
  }

  // discardDrafts: the user chose "Delete and sign out".
  async function doSignOut(discardDrafts: boolean) {
    if (busy) return;
    setBusy(true);
    setProblem(null);
    // True unless we stopped because records are waiting (then saving is
    // already possible again).
    let attempted = true;
    try {
      // Stops new records, lets any save in progress finish, then counts what
      // exists only on this phone, so nothing can slip in between.
      if ((await prepareSignOut({ discardDrafts })) > 0) {
        attempted = false;
        setProblem('You cannot sign out yet. Something is still only on this phone.');
        return;
      }
      // This phone only. Works offline.
      await supabase.auth.signOut({ scope: 'local' });
    } catch {
      // Handled below.
    } finally {
      // Normally the session is gone now and _layout.tsx clears the phone. If
      // it is still there, signing out did not happen: reconnect, which also
      // allows saving again, and say so.
      if (attempted) {
        const { data } = await supabase.auth.getSession().catch(() => ({ data: { session: null } }));
        if (data.session) {
          await startSync().catch(() => {});
          setProblem('Sign-out did not work. Please try again.');
        }
      }
      setBusy(false);
    }
  }

  return (
    <>
      {waiting !== null && waiting > 0 ? (
        <Notice text="You can sign out once everything has uploaded." />
      ) : null}
      {notSent > 0 ? <Notice kind="problem" text={NOT_SENT_BLOCKS_SIGN_OUT} /> : null}
      {problem ? <Notice kind="problem" text={problem} /> : null}
      <Button
        kind="secondary"
        label={busy ? 'Signing out…' : 'Sign out'}
        onPress={signOut}
        disabled={busy || waiting === null || waiting > 0 || notSent > 0}
      />
    </>
  );
}
