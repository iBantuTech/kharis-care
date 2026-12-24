// The "Your notes" section of the visit screen (Task 18c): the note box, the
// carer's current notes, and "Correct this note". See
// mobile/docs/tasks-and-notes.md.
//
// - A note is never refused as too large: typing stops at 1,500 characters or
//   3,000 bytes as sent, whichever comes first (note-rules.ts).
// - What is typed is saved on the phone as it is typed (G1 condition C3): half
//   a second after the last key press, at once when the app goes to the
//   background, and when the screen closes. The draft comes back when the
//   carer opens the visit again after a kill, a restart or a flat battery.
// - Saving the note deletes the draft in the same step (database.ts), after
//   any draft save still waiting is finished, so a draft never comes back
//   after its note was saved.
// - Save and Delete remove only the draft row this box wrote or restored, so a
//   newer draft from the same visit opened again is never removed.
// - Once Save or Delete has started, no new draft save can start (from typing,
//   the box losing focus or the app going to the background) until it is done
//   or has failed, so saved or deleted words never come back as a draft.
// - A note cannot be withdrawn, only corrected by a new note.
//
// Nothing here is logged: never the words or the draft.

import { useCallback, useEffect, useRef, useState } from 'react';
import { Alert, AppState, StyleSheet, Text, TextInput, View } from 'react-native';

import type { Identity } from '@/lib/identity';
import {
  deleteDraft,
  saveDraft,
  saveVisitNote,
  SavingClosedError,
  trackDraftWrite,
} from '@/lib/powersync/database';
import { DRAFT_SAVE_DELAY_MS } from '@/lib/visits/constants';
import { EVENT_STATUS_WORDS, type EventStatus, rejectedRecordWords } from '@/lib/visits/event-words';
import { clockTime, dayName } from '@/lib/visits/format';
import { fitNote, noteBody, roomLeft } from '@/lib/visits/note-rules';
import type { DraftRow, NoteView } from '@/lib/visits/use-visit-records';

import { Button, layout, Notice, StatusWord, type Tone, useColors } from './ui';

const STATUS_TONES: Record<EventStatus, Tone> = {
  waiting: 'waiting',
  uploaded: 'plain',
  saved: 'good',
  rejected: 'bad',
};

const NOT_SAVED =
  'This could not be saved on the phone. Please try again. If it happens again, tell your manager.';
const NOT_DELETED = 'This note could not be deleted on the phone. Please try again.';

// The open box: a new note (corrects null) or a correction of a note.
type Editor = { corrects: string | null; text: string };

export function NotesSection(props: {
  identity: Identity;
  visitId: string;
  loaded: boolean;
  notes: NoteView[];
  draft: DraftRow | null;
  // The time now, from the screen (refreshed every half minute): for "Today".
  now: number;
  // Goes up by one each time a task's "Add a note" is tapped.
  openRequest: number;
  // A note was saved: the screen may ask "Check in now?".
  onSaved: () => void;
}) {
  const colors = useColors();
  const { identity, visitId, loaded, notes, draft, now, openRequest, onSaved } = props;
  const userId = identity.userId;
  const [editor, setEditorState] = useState<Editor | null>(null);
  const [full, setFull] = useState(false);
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const [deleting, setDeleting] = useState(false);

  // The box as the timers and listeners see it (state would be stale there).
  const editorRef = useRef<Editor | null>(null);
  const setEditor = useCallback((next: Editor | null) => {
    editorRef.current = next;
    setEditorState(next);
  }, []);

  // --- Draft saving ---------------------------------------------------------------

  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  // Draft saves run one after another; a note is saved only after the last.
  const draftWrites = useRef<Promise<void>>(Promise.resolve());
  // True while Save or Delete runs: no new draft save may start then
  // (CodeRabbit, 2026-12-24).
  const closing = useRef(false);
  // The draft row this box wrote or restored (null: none of its own), so
  // Save and Delete never remove a newer draft (CodeRabbit, 2026-12-24).
  const myDraftId = useRef<string | null>(null);
  // True while the box is on screen: after the screen closes, nothing here may
  // start a new draft save (CodeRabbit, 2026-12-24).
  const mounted = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  const writeDraftNow = useCallback(() => {
    if (timer.current) clearTimeout(timer.current);
    timer.current = null;
    if (closing.current) return;
    const open = editorRef.current;
    if (!open) return;
    draftWrites.current = draftWrites.current
      .then(() => saveDraft({ userId, visitId, corrects: open.corrects, body: open.text }))
      .then((id) => {
        // null: blank words removed the row, or saving is closed for sign-out.
        myDraftId.current = id;
      })
      .catch(() => {
        // Only a help. The words are still in the box.
      });
    // So a sign-out that starts now waits for these words (database.ts).
    trackDraftWrite(draftWrites.current);
  }, [userId, visitId]);

  const scheduleDraft = useCallback(() => {
    if (timer.current) clearTimeout(timer.current);
    timer.current = setTimeout(writeDraftNow, DRAFT_SAVE_DELAY_MS);
  }, [writeDraftNow]);

  // At once when the app leaves the screen, and when this screen closes.
  useEffect(() => {
    const subscription = AppState.addEventListener('change', (state) => {
      if (state !== 'active' && timer.current) writeDraftNow();
    });
    return () => {
      subscription.remove();
      if (timer.current) writeDraftNow();
    };
  }, [writeDraftNow]);

  // The draft comes back once, when the visit is opened again.
  const restored = useRef(false);
  useEffect(() => {
    if (!loaded || restored.current) return;
    restored.current = true;
    if (draft?.body && !editorRef.current) {
      myDraftId.current = draft.id;
      setEditor({ corrects: draft.corrects, text: draft.body });
    }
  }, [loaded, draft, setEditor]);

  // "Add a note" from a task: a new note, unless a box is open already.
  // A request made while loading waits until the records (the draft included)
  // are read; the restore above runs first, so a saved draft wins over an
  // empty box (CodeRabbit, 2026-12-24).
  const lastRequest = useRef(openRequest);
  useEffect(() => {
    if (!loaded || openRequest === lastRequest.current) return;
    lastRequest.current = openRequest;
    if (!editorRef.current) {
      myDraftId.current = null;
      setProblem(null);
      setFull(false);
      setEditor({ corrects: null, text: '' });
    }
  }, [loaded, openRequest, setEditor]);

  // --- The box --------------------------------------------------------------------

  function type(next: string) {
    const open = editorRef.current;
    if (!open) return;
    const fitted = fitNote(next);
    setFull(fitted.cut);
    setEditor({ ...open, text: fitted.text });
    scheduleDraft();
  }

  // Never before the draft is read: an empty box would replace it.
  function open(corrects: string | null, text: string) {
    if (!loaded) return;
    myDraftId.current = null;
    setProblem(null);
    setFull(false);
    setEditor({ corrects, text });
  }

  // The box closes only once its draft is really gone, blank box or not: the
  // phone may still hold older words that would come back next time
  // (CodeRabbit, 2026-12-23 and 2026-12-24).
  async function close() {
    // Save or Delete already running (a fast second tap): do nothing.
    if (closing.current) return;
    if (timer.current) clearTimeout(timer.current);
    timer.current = null;
    closing.current = true;
    setDeleting(true);
    try {
      await draftWrites.current;
      try {
        // After the box's own draft saves (above), so this is its newest row.
        await deleteDraft({ userId, draftId: myDraftId.current });
      } catch {
        // The screen was closed meanwhile: write nothing, so a newer draft is
        // never overwritten. The phone keeps the draft it had.
        if (!mounted.current) return;
        setProblem(NOT_DELETED);
        // The box stays open and is saved again as a draft (a blank box clears
        // the older words). The timer fires after the box is unlocked.
        scheduleDraft();
        return;
      }
      myDraftId.current = null;
      setProblem(null);
      setEditor(null);
    } finally {
      closing.current = false;
      setDeleting(false);
    }
  }

  function cancel() {
    if (!editor) return;
    if (editor.text.trim() === '') return void close();
    Alert.alert('Your note', 'Delete this unsaved note?', [
      { text: 'Keep writing', style: 'cancel' },
      { text: 'Delete', style: 'destructive', onPress: () => void close() },
    ]);
  }

  async function save() {
    const current = editorRef.current;
    const body = current ? noteBody(current.text) : null;
    // closing, not saving: a state value changes only at the next refresh, so
    // a fast second tap would pass it and save the note twice.
    if (!current || !body || saving || closing.current) return;
    // Any draft save still waiting is written now, not dropped: if saving
    // the note fails, the newest words are kept (CodeRabbit, 2026-12-23).
    // All draft saves finish first, so none can follow the note.
    if (timer.current) writeDraftNow();
    closing.current = true;
    setSaving(true);
    setProblem(null);
    try {
      await draftWrites.current;
      await saveVisitNote({
        userId,
        agencyId: identity.agencyId,
        membershipId: identity.membershipId,
        visitId,
        body,
        corrects: current.corrects,
        writtenAt: Date.now(),
        // After the box's own draft saves (above), so this is its newest row.
        draftId: myDraftId.current,
      });
      myDraftId.current = null;
      setEditor(null);
      setFull(false);
      onSaved();
    } catch (e) {
      setProblem(e instanceof SavingClosedError ? e.message : NOT_SAVED);
    } finally {
      closing.current = false;
      setSaving(false);
    }
  }

  const text = [layout.text, { color: colors.text }];
  const corrected = editor?.corrects ? notes.find((note) => note.id === editor.corrects) : null;
  const body = editor ? noteBody(editor.text) : null;
  const unchanged = corrected !== null && corrected !== undefined && body === corrected.body;
  const left = editor ? roomLeft(editor.text) : 0;

  return (
    <>
      <Text accessibilityRole="header" style={[layout.section, { color: colors.text }]}>
        Your notes
      </Text>

      {editor ? (
        <View style={[layout.box, { borderColor: colors.border }]}>
          <Text style={[layout.big, { color: colors.text }]}>
            {editor.corrects ? 'Correct this note' : 'New note'}
          </Text>
          <TextInput
            accessibilityLabel={editor.corrects ? 'Corrected note' : 'Note'}
            multiline
            value={editor.text}
            onChangeText={type}
            onBlur={writeDraftNow}
            editable={!saving && !deleting}
            style={[
              styles.input,
              { color: colors.text, borderColor: colors.border, backgroundColor: colors.background },
            ]}
          />
          <Text style={[layout.small, { color: colors.muted }]}>
            {left > 0 ? `${left.toLocaleString('en-GB')} characters left` : 'The note is full.'}
          </Text>
          {full && left > 0 ? (
            <Text style={[layout.small, { color: colors.muted }]}>Some of the pasted words did not fit.</Text>
          ) : null}
          {problem ? <Notice kind="problem" text={problem} /> : null}
          <Button
            label={editor.corrects ? 'Save correction' : 'Save note'}
            onPress={save}
            disabled={saving || deleting || body === null || unchanged}
          />
          <Button kind="secondary" label="Cancel" onPress={cancel} disabled={saving || deleting} />
        </View>
      ) : (
        <Button
          kind="secondary"
          label="Add a note"
          onPress={() => open(null, '')}
          disabled={!loaded}
        />
      )}

      {notes.map((note) => (
        <View key={note.id} style={[layout.box, { borderColor: colors.border }]}>
          <View style={layout.words}>
            <Text style={[layout.big, { color: colors.text }]}>
              {note.occurredAt === null
                ? '--:--'
                : `${dayName(note.occurredAt, now)}, ${clockTime(note.occurredAt)}`}
            </Text>
            {note.corrects ? <StatusWord text="Correction" tone="active" /> : null}
          </View>
          <Text style={text}>{note.body}</Text>
          <StatusWord text={EVENT_STATUS_WORDS[note.status]} tone={STATUS_TONES[note.status]} />
          {note.status === 'rejected' ? (
            <Text style={[layout.small, { color: colors.text }]}>
              {rejectedRecordWords('note', note.rejectedReason)}
            </Text>
          ) : null}
          <Button
            kind="secondary"
            label="Correct this note"
            onPress={() => open(note.id, note.body)}
            disabled={editor !== null || !loaded}
          />
        </View>
      ))}
    </>
  );
}

const styles = StyleSheet.create({
  input: {
    minHeight: 140,
    borderWidth: 1,
    borderRadius: 8,
    padding: 12,
    fontSize: 18,
    textAlignVertical: 'top',
  },
});
