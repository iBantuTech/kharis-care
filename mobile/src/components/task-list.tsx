// The "Tasks" section of the visit screen (Task 18c): the visit's planned
// tasks by care area, each with Done and Not done, its current answer and
// where that answer has got to. See mobile/docs/tasks-and-notes.md.
//
// Never blocks care: an answer is saved with or without a check-in, on a
// cancelled visit, and on a withdrawn task. A change is a new answer that
// corrects the old one. Nothing here is logged: not the label, not the answer.

import { useState } from 'react';
import { StyleSheet, Text, View } from 'react-native';

import type { Identity } from '@/lib/identity';
import { saveAnswer, SavingClosedError } from '@/lib/powersync/database';
import { EVENT_STATUS_WORDS, type EventStatus, rejectedRecordWords } from '@/lib/visits/event-words';
import {
  answerWords,
  isSameAnswer,
  NOT_THERE_LINE,
  NOTE_OFFER_LINE,
  offersNote,
  type Outcome,
  type Reason,
  REASON_WORDS,
  REASONS,
  showsNotThereLine,
  type TaskGroup,
} from '@/lib/visits/task-rules';
import type { TaskView } from '@/lib/visits/use-visit-records';

import { Button, layout, Notice, StatusWord, type Tone, useColors } from './ui';

const STATUS_TONES: Record<EventStatus, Tone> = {
  waiting: 'waiting',
  uploaded: 'plain',
  saved: 'good',
  rejected: 'bad',
};

const NOT_SAVED =
  'This could not be saved on the phone. Please try again. If it happens again, tell your manager.';

export function TaskList(props: {
  identity: Identity;
  visitId: string;
  groups: TaskGroup<TaskView>[];
  // An answer was saved: the screen may ask "Check in now?".
  onSaved: () => void;
  // "Add a note" under "Another reason".
  onAddNote: () => void;
}) {
  const colors = useColors();
  const { groups } = props;
  return (
    <>
      <Text accessibilityRole="header" style={[layout.section, { color: colors.text }]}>
        Tasks
      </Text>
      {groups.length === 0 ? (
        <Text style={[layout.text, { color: colors.muted }]}>No tasks for this visit.</Text>
      ) : (
        groups.map((group) => (
          <View key={group.area} style={styles.group}>
            <Text accessibilityRole="header" style={[layout.big, { color: colors.text }]}>
              {group.words}
            </Text>
            {group.tasks.map((task) => (
              <TaskRow key={task.id} {...props} task={task} />
            ))}
          </View>
        ))
      )}
    </>
  );
}

// 'idle': the usual buttons. 'outcome': Done / Not done / Go back (after
// Change or Record it anyway). 'reason': the six reasons and Go back.
type Mode = 'idle' | 'outcome' | 'reason';

function TaskRow({
  identity,
  visitId,
  task,
  onSaved,
  onAddNote,
}: {
  identity: Identity;
  visitId: string;
  task: TaskView;
  onSaved: () => void;
  onAddNote: () => void;
}) {
  const colors = useColors();
  const [mode, setMode] = useState<Mode>('idle');
  const [saving, setSaving] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const { answer, withdrawn } = task;

  async function choose(outcome: Outcome, reason: Reason | null) {
    if (saving) return;
    setProblem(null);
    if (isSameAnswer(answer, outcome, reason)) {
      setMode('idle');
      return;
    }
    setSaving(true);
    try {
      await saveAnswer({
        agencyId: identity.agencyId,
        membershipId: identity.membershipId,
        visitId,
        visitTaskId: task.id,
        outcome,
        reason,
        corrects: answer?.id ?? null,
        answeredAt: Date.now(),
      });
      setMode('idle');
      onSaved();
    } catch (e) {
      setProblem(e instanceof SavingClosedError ? e.message : NOT_SAVED);
    } finally {
      setSaving(false);
    }
  }

  const text = [layout.text, { color: colors.text }];
  const outcomeButtons = (
    <View style={styles.pair}>
      <View style={styles.half}>
        <Button label="Done" onPress={() => choose('done', null)} disabled={saving} />
      </View>
      <View style={styles.half}>
        <Button
          label="Not done"
          kind="secondary"
          onPress={() => setMode('reason')}
          disabled={saving}
        />
      </View>
    </View>
  );

  return (
    <View
      style={[
        layout.box,
        { borderColor: colors.border },
        withdrawn && { backgroundColor: colors.cancelled },
      ]}>
      <Text style={[layout.big, { color: colors.text }]}>{task.label ?? 'Task'}</Text>
      {withdrawn ? <Text style={text}>No longer needed</Text> : null}

      {answer ? (
        <>
          <Text style={text}>{answerWords(answer.outcome, answer.reason)}</Text>
          <StatusWord text={EVENT_STATUS_WORDS[answer.status]} tone={STATUS_TONES[answer.status]} />
          {answer.status === 'rejected' ? (
            <Text style={[layout.small, { color: colors.text }]}>
              {rejectedRecordWords('answer', answer.rejectedReason)}
            </Text>
          ) : null}
        </>
      ) : null}

      {showsNotThereLine(answer) ? <Notice text={NOT_THERE_LINE} /> : null}
      {offersNote(answer) ? (
        <Notice text={NOTE_OFFER_LINE} action={{ label: 'Add a note', onPress: onAddNote }} />
      ) : null}
      {problem ? <Notice kind="problem" text={problem} /> : null}

      {mode === 'reason' ? (
        <>
          {REASONS.map((reason) => (
            <Button
              key={reason}
              kind="secondary"
              label={REASON_WORDS[reason]}
              onPress={() => choose('not_done', reason)}
              disabled={saving}
            />
          ))}
          <Button kind="secondary" label="Go back" onPress={() => setMode('idle')} disabled={saving} />
        </>
      ) : mode === 'outcome' ? (
        <>
          {outcomeButtons}
          <Button kind="secondary" label="Go back" onPress={() => setMode('idle')} disabled={saving} />
        </>
      ) : answer ? (
        <Button kind="secondary" label="Change" onPress={() => setMode('outcome')} disabled={saving} />
      ) : withdrawn ? (
        <Button
          kind="secondary"
          label="Record it anyway"
          onPress={() => setMode('outcome')}
          disabled={saving}
        />
      ) : (
        outcomeButtons
      )}
    </View>
  );
}

const styles = StyleSheet.create({
  group: { gap: 12 },
  pair: { flexDirection: 'row', gap: 12 },
  half: { flex: 1 },
});
