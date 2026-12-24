// Tasks, answers and notes as the screens show them (Task 18c), read from the
// phone's own database only, so it works the same in airplane mode. The same
// pattern as use-visits.ts.
//
// Each record is shown once: a rejected copy is shown instead of the phone's
// own record, until the server's copy arrives (someone accepted it). Only the
// signed-in user's rejected copies are read. A record never looks uploaded
// when it is not: while it is in the upload queue, or before the queue has
// been read for the rows on screen, it counts as waiting.
//
// Nothing here is logged: no label, answer or words.

import { useQuery, useStatus } from '@powersync/react-native';
import { useCallback, useEffect, useMemo, useState } from 'react';

import type { Identity } from '@/lib/identity';
import { removeAcceptedCopies, unfiledRecordIds } from '@/lib/powersync/database';

import { type EventStatus, eventStatus } from './event-words.ts';
import { currentNotes } from './note-rules.ts';
import { currentAnswer, groupTasks, type TaskGroup } from './task-rules.ts';
import { readTime } from './visit-rules.ts';

// --- The upload queue ------------------------------------------------------------

type RecordKind = 'visit_task_results' | 'visit_notes';

// The ids of the records of one kind that are in the upload queue or rejected.
// The queue does not announce its changes, so it is read again whenever the
// sync status or the rows change. `rows` says for which rows it was read:
// until it fits, every record counts as waiting.
function useUnfiled(kind: RecordKind, rows: unknown): (id: string) => boolean {
  const status = useStatus();
  const [queue, setQueue] = useState<{ ids: Set<string>; rows: unknown }>({
    ids: new Set(),
    rows: null,
  });
  useEffect(() => {
    let current = true;
    unfiledRecordIds(kind)
      .then(({ queued, rejected }) => {
        if (current) setQueue({ ids: new Set([...queued, ...rejected]), rows });
      })
      .catch(() => {
        // Stays "waiting" until the next change.
      });
    return () => {
      current = false;
    };
  }, [kind, status, rows]);
  return useCallback((id: string) => queue.rows !== rows || queue.ids.has(id), [queue, rows]);
}

// A rejected record that someone accepted is an ordinary one now.
function useRemoveAccepted(rows: unknown): void {
  useEffect(() => {
    removeAcceptedCopies().catch(() => {});
  }, [rows]);
}

type Source = 'record' | 'rejected';

function statusOf(
  row: { id: string; received_at: string | null; source: Source },
  unfiled: (id: string) => boolean,
): EventStatus {
  return eventStatus({
    receivedAt: row.received_at,
    rejected: row.source === 'rejected',
    waiting: unfiled(row.id),
  });
}

// --- One visit ----------------------------------------------------------------------

type TaskSqlRow = {
  id: string;
  label: string | null;
  area: string | null;
  sort_order: number | string | null;
  created_at: string | null;
  withdrawn_at: string | null;
};

const TASKS_SQL = `
  SELECT id, label, area, sort_order, created_at, withdrawn_at
    FROM visit_tasks
   WHERE visit_id = ?1`;

type AnswerSqlRow = {
  id: string;
  visit_task_id: string | null;
  outcome: string | null;
  reason: string | null;
  corrects: string | null;
  occurred_at: string | null;
  received_at: string | null;
  reason_code: string | null;
  source: Source;
};

const ANSWERS_SQL = `
  SELECT id, visit_task_id, outcome, reason, corrects, occurred_at, received_at,
         NULL AS reason_code, 'record' AS source
    FROM visit_task_results
   WHERE visit_id = ?1
     AND (received_at IS NOT NULL OR id NOT IN (SELECT id FROM held_task_results))
  UNION ALL
  SELECT id, visit_task_id, outcome, reason, corrects, occurred_at, NULL, reason_code, 'rejected'
    FROM held_task_results
   WHERE visit_id = ?1 AND user_id = ?2
     AND id NOT IN (SELECT id FROM visit_task_results WHERE received_at IS NOT NULL)`;

type NoteSqlRow = {
  id: string;
  body: string | null;
  corrects: string | null;
  occurred_at: string | null;
  received_at: string | null;
  reason_code: string | null;
  source: Source;
};

const NOTES_SQL = `
  SELECT id, body, corrects, occurred_at, received_at, NULL AS reason_code, 'record' AS source
    FROM visit_notes
   WHERE visit_id = ?1
     AND (received_at IS NOT NULL OR id NOT IN (SELECT id FROM held_visit_notes))
  UNION ALL
  SELECT id, body, corrects, occurred_at, NULL, reason_code, 'rejected'
    FROM held_visit_notes
   WHERE visit_id = ?1 AND user_id = ?2
     AND id NOT IN (SELECT id FROM visit_notes WHERE received_at IS NOT NULL)`;

export type DraftRow = { id: string; corrects: string | null; body: string | null };

const DRAFT_SQL = `
  SELECT id, corrects, body FROM note_drafts
   WHERE visit_id = ?1 AND user_id = ?2
   ORDER BY updated_at DESC
   LIMIT 1`;

export type AnswerView = {
  id: string;
  outcome: string | null;
  reason: string | null;
  corrects: string | null;
  occurredAt: number | null;
  receivedAt: number | null;
  status: EventStatus;
  // Why it was rejected. Null otherwise.
  rejectedReason: string | null;
};

export type TaskView = {
  id: string;
  label: string | null;
  area: string | null;
  sortOrder: number | string | null;
  // A manager took it off the visit: "No longer needed".
  withdrawn: boolean;
  // The answer that counts, if any.
  answer: AnswerView | null;
};

export type NoteView = {
  id: string;
  body: string;
  corrects: string | null;
  occurredAt: number | null;
  receivedAt: number | null;
  status: EventStatus;
  rejectedReason: string | null;
};

export type VisitRecords = {
  loaded: boolean;
  groups: TaskGroup<TaskView>[];
  // Current notes, newest first.
  notes: NoteView[];
  draft: DraftRow | null;
  // The carer already has an answer or a note on this visit.
  anyRecord: boolean;
};

export function useVisitRecords(visitId: string, identity: Identity | null): VisitRecords {
  const userId = identity?.userId ?? '';
  const tasks = useQuery<TaskSqlRow>(TASKS_SQL, [visitId]);
  const answers = useQuery<AnswerSqlRow>(ANSWERS_SQL, [visitId, userId]);
  const notes = useQuery<NoteSqlRow>(NOTES_SQL, [visitId, userId]);
  const draft = useQuery<DraftRow>(DRAFT_SQL, [visitId, userId]);

  const answerUnfiled = useUnfiled('visit_task_results', answers.data);
  const noteUnfiled = useUnfiled('visit_notes', notes.data);
  useRemoveAccepted(answers.data);
  useRemoveAccepted(notes.data);

  const groups = useMemo(() => {
    const byTask = new Map<string, AnswerView[]>();
    for (const row of answers.data) {
      if (!row.visit_task_id) continue;
      const view: AnswerView = {
        id: row.id,
        outcome: row.outcome,
        reason: row.reason,
        corrects: row.corrects,
        occurredAt: readTime(row.occurred_at),
        receivedAt: readTime(row.received_at),
        status: statusOf(row, answerUnfiled),
        rejectedReason: row.source === 'rejected' ? row.reason_code : null,
      };
      byTask.set(row.visit_task_id, [...(byTask.get(row.visit_task_id) ?? []), view]);
    }
    const views: TaskView[] = tasks.data.map((row) => ({
      id: row.id,
      label: row.label,
      area: row.area,
      sortOrder: row.sort_order,
      withdrawn: !!row.withdrawn_at,
      answer: currentAnswer(byTask.get(row.id) ?? []),
    }));
    return groupTasks(views);
  }, [tasks.data, answers.data, answerUnfiled]);

  const noteViews = useMemo(
    () =>
      currentNotes(
        notes.data.map(
          (row): NoteView => ({
            id: row.id,
            body: row.body ?? '',
            corrects: row.corrects,
            occurredAt: readTime(row.occurred_at),
            receivedAt: readTime(row.received_at),
            status: statusOf(row, noteUnfiled),
            rejectedReason: row.source === 'rejected' ? row.reason_code : null,
          }),
        ),
      ),
    [notes.data, noteUnfiled],
  );

  return {
    loaded:
      identity !== null &&
      !tasks.isLoading &&
      !answers.isLoading &&
      !notes.isLoading &&
      !draft.isLoading,
    groups,
    notes: noteViews,
    draft: draft.data[0] ?? null,
    anyRecord: answers.data.length > 0 || notes.data.length > 0,
  };
}

// --- Every visit, for the list screen ----------------------------------------------

type UnfiledSqlRow = {
  id: string;
  visit_id: string | null;
  what: 'answer' | 'note';
  occurred_at: string | null;
  received_at: string | null;
  reason_code: string | null;
  source: Source;
};

// Every answer and note the server's copy has not reached yet: waiting,
// uploaded but not confirmed, or rejected.
const UNFILED_SQL = `
  SELECT id, visit_id, 'answer' AS what, occurred_at, received_at, NULL AS reason_code,
         'record' AS source
    FROM visit_task_results
   WHERE received_at IS NULL AND id NOT IN (SELECT id FROM held_task_results)
  UNION ALL
  SELECT id, visit_id, 'answer', occurred_at, NULL, reason_code, 'rejected'
    FROM held_task_results
   WHERE user_id = ?1
     AND id NOT IN (SELECT id FROM visit_task_results WHERE received_at IS NOT NULL)
  UNION ALL
  SELECT id, visit_id, 'note', occurred_at, received_at, NULL, 'record'
    FROM visit_notes
   WHERE received_at IS NULL AND id NOT IN (SELECT id FROM held_visit_notes)
  UNION ALL
  SELECT id, visit_id, 'note', occurred_at, NULL, reason_code, 'rejected'
    FROM held_visit_notes
   WHERE user_id = ?1
     AND id NOT IN (SELECT id FROM visit_notes WHERE received_at IS NOT NULL)`;

export type OtherRecord = {
  id: string;
  visitId: string | null;
  what: 'answer' | 'note';
  occurredAt: number | null;
  status: EventStatus;
  rejectedReason: string | null;
};

export type RecordProblems = {
  // For each visit: the worst word among its answers and notes. Absent: none.
  byVisit: Map<string, 'rejected' | 'waiting'>;
  // Every answer and note not saved yet. The list shows those whose visit it
  // does not show: they can block signing out, so they must be seen.
  unsaved: OtherRecord[];
};

export function useRecordProblems(identity: Identity | null): RecordProblems {
  const rows = useQuery<UnfiledSqlRow>(UNFILED_SQL, [identity?.userId ?? '']);
  const answerUnfiled = useUnfiled('visit_task_results', rows.data);
  const noteUnfiled = useUnfiled('visit_notes', rows.data);
  useRemoveAccepted(rows.data);

  return useMemo(() => {
    const byVisit = new Map<string, 'rejected' | 'waiting'>();
    const unsaved: OtherRecord[] = [];
    for (const row of rows.data) {
      const status = statusOf(row, row.what === 'answer' ? answerUnfiled : noteUnfiled);
      if (status === 'saved') continue;
      unsaved.push({
        id: row.id,
        visitId: row.visit_id,
        what: row.what,
        occurredAt: readTime(row.occurred_at),
        status,
        rejectedReason: row.source === 'rejected' ? row.reason_code : null,
      });
      if (!row.visit_id || (status !== 'rejected' && status !== 'waiting')) continue;
      if (status === 'rejected' || !byVisit.has(row.visit_id)) byVisit.set(row.visit_id, status);
    }
    unsaved.sort((a, b) => (a.occurredAt ?? 0) - (b.occurredAt ?? 0));
    return { byVisit, unsaved };
  }, [rows.data, answerUnfiled, noteUnfiled]);
}
