// The rules for care tasks and their answers (Task 18c): the care areas and
// reasons in plain words, how tasks are grouped and ordered, which answer is
// current, and when the two plain lines under a task are shown.
//
// The codes and their words are the server's (backend/docs/care-tasks.md).
// An answer holds codes only, never free text: words about a client go in a
// note.
//
// Pure: no database, no network, no screen. Tested in
// mobile/tests/task-rules.test.ts. Never log a task's label.

import { currentNotes, type NoteForOrder } from './note-rules.ts';
import { readNumber } from './visit-rules.ts';

// --- Care areas -------------------------------------------------------------------

// The nine areas of the old paper care plan, plus "other", in the plan's order.
// The screen shows the groups in this order (the owner's decision, 2026-12-22).
export const AREAS = [
  'safe_environment',
  'communication',
  'breathing',
  'eating_drinking',
  'elimination',
  'personal_cleansing_dressing',
  'body_temperature',
  'mobilising',
  'sleeping',
  'other',
] as const;

export type Area = (typeof AREAS)[number];

export const AREA_WORDS: Record<Area, string> = {
  safe_environment: 'Safe environment',
  communication: 'Communication',
  breathing: 'Breathing',
  eating_drinking: 'Eating and drinking',
  elimination: 'Elimination',
  personal_cleansing_dressing: 'Personal cleansing and dressing',
  body_temperature: 'Body temperature',
  mobilising: 'Mobilising',
  sleeping: 'Sleeping',
  other: 'Other',
};

// An area this app does not know (added later) or an empty one: "other", so
// the task is still shown.
export function areaOf(code: string | null | undefined): Area {
  return (AREAS as readonly string[]).includes(code ?? '') ? (code as Area) : 'other';
}

// --- Answers ------------------------------------------------------------------------

export type Outcome = 'done' | 'not_done';

// Why a task was not done, in the order the carer sees them.
export const REASONS = [
  'client_declined',
  'client_unwell',
  'client_unavailable',
  'not_needed_today',
  'could_not_complete',
  'other',
] as const;

export type Reason = (typeof REASONS)[number];

export const REASON_WORDS: Record<Reason, string> = {
  client_declined: 'Client said no',
  client_unwell: 'Client was unwell',
  client_unavailable: 'Client was not there',
  not_needed_today: 'Not needed today',
  could_not_complete: 'Could not finish it',
  other: 'Another reason',
};

// The words for an answer: "Done", or "Not done: Client said no". A reason
// this app does not know shows as "Another reason".
export function answerWords(outcome: string | null, reason: string | null): string {
  if (outcome === 'done') return 'Done';
  const known = (REASONS as readonly string[]).includes(reason ?? '');
  return `Not done: ${REASON_WORDS[known ? (reason as Reason) : 'other']}`;
}

// --- Grouping the tasks -------------------------------------------------------------

// What groupTasks() needs of a task. sortOrder may arrive as a number or as
// text.
export type TaskForGroup = {
  id: string;
  area: string | null;
  label: string | null;
  sortOrder: number | string | null;
};

export type TaskGroup<T> = { area: Area; words: string; tasks: T[] };

// By sort order (a missing one last), then by label, as the server says, then
// by id, so the order never jumps.
function taskOrder(a: TaskForGroup, b: TaskForGroup): number {
  const orderA = readNumber(a.sortOrder) ?? Infinity;
  const orderB = readNumber(b.sortOrder) ?? Infinity;
  if (orderA !== orderB) return orderA < orderB ? -1 : 1;
  const byLabel = (a.label ?? '').localeCompare(b.label ?? '');
  if (byLabel !== 0) return byLabel;
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
}

// The tasks by care area, in the paper plan's order. Empty groups are left out.
export function groupTasks<T extends TaskForGroup>(tasks: readonly T[]): TaskGroup<T>[] {
  return AREAS.map((area) => ({
    area,
    words: AREA_WORDS[area],
    tasks: tasks.filter((task) => areaOf(task.area) === area).sort(taskOrder),
  })).filter((group) => group.tasks.length > 0);
}

// --- The current answer -------------------------------------------------------------

export type AnswerForOrder = NoteForOrder & { outcome: string | null; reason: string | null };

// The answer that counts for ONE task: the same rule as for notes
// (backend/docs/care-tasks.md, "The current answer"): leave out every answer
// that another answer corrects, then take the newest. Pass every answer this
// phone knows for the task, waiting and rejected ones included. null: none.
export function currentAnswer<T extends AnswerForOrder>(answers: readonly T[]): T | null {
  return currentNotes(answers)[0] ?? null;
}

// The carer chose what is already the answer: nothing new is saved (the
// owner's decision, 2026-12-22).
export function isSameAnswer(
  current: { outcome: string | null; reason: string | null } | null,
  outcome: Outcome,
  reason: Reason | null,
): boolean {
  if (!current || current.outcome !== outcome) return false;
  return outcome === 'done' || current.reason === reason;
}

// --- The plain lines under a task ---------------------------------------------------

// A welfare concern. Never blocks anything; the manager flag comes in Phase 2.
export const NOT_THERE_LINE = 'If the client did not answer the door, call the office now.';

// Offers a note, never asks for one.
export const NOTE_OFFER_LINE = 'Add a note about this?';

type CurrentAnswer = { outcome: string | null; reason: string | null } | null;

export function showsNotThereLine(answer: CurrentAnswer): boolean {
  return answer?.outcome === 'not_done' && answer.reason === 'client_unavailable';
}

export function offersNote(answer: CurrentAnswer): boolean {
  return answer?.outcome === 'not_done' && answer.reason === 'other';
}
