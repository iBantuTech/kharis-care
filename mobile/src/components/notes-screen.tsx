// The notes screen of the Task 9 sync probe: add short notes, see them sync,
// and sign out. DEVELOPMENT BUILDS ONLY since Task 17: opened through
// app/dev-notes.tsx. It goes away together with the sync_probe table.
//
// A note is saved on the phone at once (online or not) and PowerSync
// uploads it when it can. Labels: "Waiting to upload" (still in the upload
// queue), "Uploaded, waiting for confirmation" (the server filed it, its
// copy is not back yet), "Saved" (the server's copy, with created_at, has
// arrived), "Rejected" (the server did not file it; a copy is kept in
// held_notes, with the reason). A rejected note never looks uploaded.
// The wording is the owner's (2026-12-16); see mobile/docs/held-notes.md.
//
// Sign-out is disabled while any note exists only on this phone: waiting to
// upload (the user's decision, 2026-12-12) or rejected and not sent
// (Task 13b). So it can never be wiped by signing out.
// Nothing on this screen is logged.

import { useQuery, useStatus } from '@powersync/react-native';
import { useEffect, useState } from 'react';
import {
  FlatList,
  KeyboardAvoidingView,
  Pressable,
  StyleSheet,
  Text,
  TextInput,
  useColorScheme,
  View,
} from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

import { getCachedIdentity, type Identity } from '@/lib/identity';
import {
  prepareSignOut,
  removeAcceptedCopies,
  SavingClosedError,
  saveNote,
  startSync,
  unfiledNoteIds,
  waitingUploadCount,
} from '@/lib/powersync/database';
import type { HeldNoteRow, SyncProbeRow } from '@/lib/powersync/schema';
import { supabase } from '@/lib/supabase';

const MAX_NOTE = 200;

// Development builds only (Task 10, sync tests): a production bundle never
// contains the dev tools (__DEV__ is false there and the bundler removes
// this require).
const devTools: typeof import('@/components/dev-tools') | null = __DEV__
  ? // A plain import would put the dev tools in every build; require() inside
    // the __DEV__ check is what keeps them out of production.
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    require('@/components/dev-tools')
  : null;

type NoteRow = Pick<SyncProbeRow, 'id' | 'note' | 'corrects' | 'device_created_at' | 'created_at'> &
  // Set only on a rejected note.
  Pick<HeldNoteRow, 'state' | 'reason_code'>;

// The synced notes and this user's rejected ones, each note once:
// - a note with a rejected copy is shown as rejected, never as uploaded;
// - unless the server's copy has arrived (someone accepted it): then it is
//   an ordinary saved note.
// julianday(): the phone and the server write times slightly differently.
const NOTES_SQL = `
  SELECT * FROM (
    SELECT id, note, corrects, device_created_at, created_at,
           NULL AS state, NULL AS reason_code
      FROM sync_probe
     WHERE created_at IS NOT NULL OR id NOT IN (SELECT id FROM held_notes)
    UNION ALL
    SELECT id, note, corrects, device_created_at, NULL AS created_at,
           state, reason_code
      FROM held_notes
     WHERE user_id = ?
       AND id NOT IN (SELECT id FROM sync_probe WHERE created_at IS NOT NULL)
  )
  ORDER BY julianday(device_created_at) DESC`;

// Why a note was rejected, in plain words.
const ACCESS_CHANGED_TEXT =
  'Your access changed before this note was saved. It is kept safely for your manager to decide.';
const INVALID_TEXT =
  'The system could not accept this note. It is kept safely. Please tell your manager.';
const REJECTED_REASONS: Record<string, string> = {
  author_not_active: ACCESS_CHANGED_TEXT,
  access_changed: ACCESS_CHANGED_TEXT,
  agency_contained:
    "Your agency's account is on hold. This note is kept safely for the people above you to decide.",
  invalid_record: INVALID_TEXT,
  not_sent:
    'This note could not be sent. It is still on this phone. Please tell your manager.',
};
const REJECTED_BANNER =
  'Rejected means a note was not added to the records. It has not been lost. ' +
  'The reason is under each note.';
const NOT_SENT_BLOCKS_SIGN_OUT =
  'You cannot sign out yet. A note that could not be sent is only on this phone.';

const countNotes = (count: number) => `${count} ${count === 1 ? 'note' : 'notes'}`;

function formatTime(iso: string | null | undefined): string {
  if (!iso) return '';
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return '';
  return date.toLocaleString([], {
    day: 'numeric',
    month: 'short',
    hour: '2-digit',
    minute: '2-digit',
  });
}

export default function NotesScreen() {
  const dark = useColorScheme() === 'dark';
  const colors = dark ? darkColors : lightColors;

  const status = useStatus();
  const [identity, setIdentity] = useState<Identity | null>(null);
  const { data: notes } = useQuery<NoteRow>(NOTES_SQL, [identity?.userId ?? '']);
  const [draft, setDraft] = useState('');
  const [saving, setSaving] = useState(false);
  const [signingOut, setSigningOut] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  // null until the first count is known: sign-out stays disabled until then.
  const [waiting, setWaiting] = useState<number | null>(null);
  // Ids of notes still in the upload queue and of rejected ones (for the
  // labels), and the list they were read for.
  const [queue, setQueue] = useState<{
    ids: Set<string>;
    rejected: Set<string>;
    notes: readonly NoteRow[] | null;
  }>({ ids: new Set(), rejected: new Set(), notes: null });

  useEffect(() => {
    getCachedIdentity().then(setIdentity);
  }, []);

  // PowerSync's upload queue does not push updates, so re-read it whenever
  // the sync status or the list changes.
  useEffect(() => {
    let current = true;
    Promise.all([waitingUploadCount(), unfiledNoteIds()])
      .then(([count, { queued, rejected }]) => {
        if (!current) return;
        setWaiting(count);
        setQueue({ ids: queued, rejected, notes });
      })
      .catch(() => {
        if (current) setWaiting(null);
      });
    return () => {
      current = false;
    };
  }, [status, notes]);

  // A rejected note that someone accepted has come back as a saved note: its
  // copy on this phone is no longer needed. The list already hides it.
  useEffect(() => {
    removeAcceptedCopies().catch(() => {
      // Tried again the next time the list changes.
    });
  }, [notes]);

  const rejected = notes.filter((note) => note.state).length;
  const notSent = notes.filter((note) => note.state === 'not_sent').length;

  const trimmed = draft.trim();
  const canAdd =
    !!identity && trimmed.length > 0 && trimmed.length <= MAX_NOTE && !saving && !signingOut;

  // Saves the text in the box: as a plain note (corrects = null), or as a
  // correction of an earlier note (the dev-only "Correct this note" button).
  async function saveDraft(corrects: string | null) {
    if (!canAdd || !identity) return;
    setSaving(true);
    setProblem(null);
    try {
      await saveNote({
        agencyId: identity.agencyId,
        membershipId: identity.membershipId,
        note: trimmed,
        corrects,
      });
      setDraft('');
    } catch (e) {
      setProblem(
        e instanceof SavingClosedError
          ? e.message
          : 'The note could not be saved on this phone. Please try again.',
      );
    } finally {
      setSaving(false);
    }
  }

  const addNote = () => saveDraft(null);
  const correctNote = (id: string) => saveDraft(id);

  async function signOut() {
    if (signingOut || saving) return;
    setSigningOut(true);
    setProblem(null);
    // True unless we stopped because notes are waiting (then the gate is
    // already open again).
    let attempted = true;
    try {
      // Closes the save gate, lets any save in progress finish, then counts
      // the notes that exist only on this phone, so no note can slip in
      // between the check and sign-out.
      const count = await prepareSignOut();
      if (count > 0) {
        attempted = false;
        const stillQueued = await waitingUploadCount();
        setWaiting(stillQueued);
        if (stillQueued === 0) setProblem(NOT_SENT_BLOCKS_SIGN_OUT);
        return;
      }
      // This phone only: the local session is removed first (works
      // offline), then only this phone's session is revoked on the server.
      // Other devices with the same login are not touched.
      await supabase.auth.signOut({ scope: 'local' });
    } catch {
      // Handled below.
    } finally {
      // Normally the session is gone now and _layout.tsx clears the phone.
      // If it is somehow still there, sign-out did not happen: reconnect,
      // which reopens saving, and say so.
      if (attempted) {
        const { data } = await supabase.auth.getSession().catch(() => ({ data: { session: null } }));
        if (data.session) {
          await startSync().catch(() => {});
          setProblem('Sign-out did not work. Please try again.');
        }
      }
      setSigningOut(false);
    }
  }

  const connection = status.connected
    ? 'Online'
    : status.connecting
      ? 'Connecting…'
      : status.downloadError
        ? 'Offline (retrying)'
        : 'Offline';

  const uploads = status.uploading
    ? 'Uploading…'
    : waiting === null
      ? 'Checking uploads…'
      : waiting > 0
        ? `${countNotes(waiting)} waiting to upload`
        : rejected > 0
          ? 'Nothing waiting to upload'
          : 'All notes uploaded';

  const lastSync = status.lastSyncedAt
    ? `Last synced at ${status.lastSyncedAt.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}`
    : 'Not synced yet';

  const signOutBlocked =
    waiting === null || waiting > 0 || notSent > 0 || signingOut || saving;

  return (
    <SafeAreaView style={[styles.screen, { backgroundColor: colors.background }]}>
      {/* "padding" on both platforms: the app is drawn edge-to-edge on
          Android, so Android no longer shrinks the screen for the keyboard. */}
      <KeyboardAvoidingView style={styles.screen} behavior="padding">
      <FlatList
        data={notes}
        keyExtractor={(item) => item.id}
        contentContainerStyle={styles.content}
        keyboardShouldPersistTaps="handled"
        ListHeaderComponent={
          <View style={styles.header}>
            <Text style={[styles.title, { color: colors.text }]}>My notes</Text>

            <View style={[styles.statusBox, { borderColor: colors.border }]}>
              <Text style={[styles.statusText, { color: colors.text }]}>{connection}</Text>
              <Text style={[styles.statusText, { color: colors.text }]}>
                {rejected > 0 ? `${uploads}. ${countNotes(rejected)} rejected.` : uploads}
              </Text>
              <Text style={[styles.statusText, { color: colors.muted }]}>{lastSync}</Text>
            </View>

            {rejected > 0 ? <Text style={styles.problem}>{REJECTED_BANNER}</Text> : null}

            <TextInput
              style={[styles.input, { color: colors.text, borderColor: colors.border }]}
              value={draft}
              onChangeText={setDraft}
              placeholder="Write a short note"
              placeholderTextColor={colors.muted}
              maxLength={MAX_NOTE}
              multiline
              editable={!saving}
              accessibilityLabel="Note"
            />
            <Text style={[styles.counter, { color: colors.muted }]}>
              {draft.length} / {MAX_NOTE}
            </Text>

            {problem ? (
              <Text style={styles.problem} accessibilityRole="alert">
                {problem}
              </Text>
            ) : null}

            <Pressable
              onPress={addNote}
              disabled={!canAdd}
              accessibilityRole="button"
              accessibilityState={{ disabled: !canAdd }}
              style={({ pressed }) => [styles.button, (!canAdd || pressed) && styles.dimmed]}>
              <Text style={styles.buttonText}>{saving ? 'Saving…' : 'Add note'}</Text>
            </Pressable>
          </View>
        }
        renderItem={({ item }) => {
          // Four honest states. A note the server's copy of which has not
          // arrived counts as waiting until the queue has been read for this
          // very list, so a new note never looks uploaded, even briefly. So
          // does a note just rejected, until the list catches up.
          const inQueue =
            queue.ids.has(item.id) ||
            (!item.created_at && (queue.notes !== notes || queue.rejected.has(item.id)));
          const state = item.state
            ? { text: 'Rejected', style: styles.rejectedLabel }
            : inQueue
              ? { text: 'Waiting to upload', style: styles.waitingLabel }
              : item.created_at
                ? { text: 'Saved', style: styles.savedLabel }
                : { text: 'Uploaded, waiting for confirmation', style: styles.confirmingLabel };
          return (
            <View style={[styles.note, { borderColor: colors.border }]}>
              <Text style={[styles.noteText, { color: colors.text }]}>{item.note}</Text>
              <Text style={[styles.noteMeta, { color: colors.muted }]}>
                {formatTime(item.device_created_at)}
              </Text>
              <Text style={[styles.label, state.style]}>{state.text}</Text>
              {item.state ? (
                <Text style={[styles.noteMeta, { color: colors.text }]}>
                  {REJECTED_REASONS[item.reason_code ?? ''] ?? INVALID_TEXT}
                </Text>
              ) : null}
              {devTools ? (
                <devTools.DevNoteExtras
                  id={item.id}
                  corrects={item.corrects ?? null}
                  // Only a Saved note (the same test as the "Saved" label):
                  // a correction must never depend on a note that could
                  // still be refused.
                  canCorrect={canAdd && !queue.ids.has(item.id) && !!item.created_at}
                  onCorrect={correctNote}
                />
              ) : null}
            </View>
          );
        }}
        ListEmptyComponent={
          <Text style={[styles.empty, { color: colors.muted }]}>No notes yet.</Text>
        }
        ListFooterComponent={
          <View style={styles.footer}>
            {waiting !== null && waiting > 0 ? (
              <Text style={[styles.statusText, { color: colors.muted }]}>
                You can sign out once all your notes have uploaded.
              </Text>
            ) : null}
            {notSent > 0 ? (
              <Text style={[styles.statusText, { color: colors.text }]}>
                {NOT_SENT_BLOCKS_SIGN_OUT}
              </Text>
            ) : null}
            <Pressable
              onPress={signOut}
              disabled={signOutBlocked}
              accessibilityRole="button"
              accessibilityState={{ disabled: signOutBlocked }}
              style={({ pressed }) => [
                styles.button,
                // Blue when it can be tapped, like the other buttons; grey
                // when it cannot.
                signOutBlocked && styles.signOutBlocked,
                (signOutBlocked || pressed) && styles.dimmed,
              ]}>
              <Text style={styles.buttonText}>{signingOut ? 'Signing out…' : 'Sign out'}</Text>
            </Pressable>
            {devTools ? <devTools.DevPanel /> : null}
          </View>
        }
      />
      </KeyboardAvoidingView>
    </SafeAreaView>
  );
}

const lightColors = { background: '#ffffff', text: '#111111', muted: '#555555', border: '#888888' };
const darkColors = { background: '#000000', text: '#f2f2f2', muted: '#bbbbbb', border: '#777777' };

const styles = StyleSheet.create({
  screen: { flex: 1 },
  content: {
    paddingHorizontal: 20,
    paddingVertical: 16,
    gap: 12,
    width: '100%',
    maxWidth: 560,
    alignSelf: 'center',
  },
  header: { gap: 12 },
  title: { fontSize: 30, fontWeight: '700' },
  statusBox: { borderWidth: 1, borderRadius: 8, padding: 12, gap: 4 },
  statusText: { fontSize: 17 },
  input: {
    minHeight: 96,
    borderWidth: 1,
    borderRadius: 8,
    paddingHorizontal: 16,
    paddingVertical: 12,
    fontSize: 18,
    textAlignVertical: 'top',
  },
  counter: { fontSize: 15, alignSelf: 'flex-end' },
  problem: {
    fontSize: 17,
    padding: 12,
    borderRadius: 8,
    backgroundColor: '#fde2e2',
    color: '#8a1111',
  },
  button: {
    minHeight: 56,
    borderRadius: 8,
    backgroundColor: '#1f5fbf',
    alignItems: 'center',
    justifyContent: 'center',
  },
  signOutBlocked: { backgroundColor: '#444444' },
  dimmed: { opacity: 0.5 },
  buttonText: { color: '#ffffff', fontSize: 20, fontWeight: '700' },
  note: { borderWidth: 1, borderRadius: 8, padding: 12, gap: 4 },
  noteText: { fontSize: 18 },
  noteMeta: { fontSize: 15 },
  label: {
    alignSelf: 'flex-start',
    fontSize: 15,
    fontWeight: '600',
    paddingHorizontal: 8,
    paddingVertical: 2,
    borderRadius: 4,
    overflow: 'hidden',
  },
  savedLabel: { backgroundColor: '#dff3e4', color: '#145a2a' },
  waitingLabel: { backgroundColor: '#fff4d6', color: '#5c4400' },
  confirmingLabel: { backgroundColor: '#e6e6e6', color: '#333333' },
  rejectedLabel: { backgroundColor: '#b3261e', color: '#ffffff' },
  empty: { fontSize: 17, paddingVertical: 16 },
  footer: { gap: 8, marginTop: 12 },
});
