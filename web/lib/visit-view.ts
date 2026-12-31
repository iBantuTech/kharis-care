// Reads the answers of list_visits and read_visit, and turns them into what the
// screens show (Task 19b). See backend/docs/manager-reads.md.
//
// An answer is checked completely first. Anything unexpected gives null, and
// the screen says "Something went wrong": never an empty list, never "Not
// done", never a visit with a part left out in silence.
//
// The coordinates and device ids stop here: they are checked and dropped.
// What is current (is_current) is decided by the server and never worked out
// again here.
//
// Pure: no network, no screen, no clock of its own. Tested in
// web/tests/visit-view.test.ts. Never log or report anything from an answer.

import { isRealDay, isRealZone, readTime } from './dates.ts';
import { answerWords, type Area, AREAS, areaOf, type VisitState } from './words.ts';

// "Arrived at ..." is shown when the phone's time and the arrival are further
// apart than this, in either direction (the owner's decision, 30 Dec 2026).
export const ARRIVED_LATER_MS = 5 * 60_000;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// The visit id in the page address. A damaged one is never sent to the server.
export function isVisitId(value: unknown): value is string {
  return typeof value === 'string' && UUID.test(value);
}

// --- Checking the shape ------------------------------------------------------------

class UnexpectedAnswer extends Error {}

function expect(condition: boolean): asserts condition {
  // No text: it could tempt somebody to add what was in the answer.
  if (!condition) throw new UnexpectedAnswer();
}

type Fields = Record<string, unknown>;

function fields(value: unknown): Fields {
  expect(typeof value === 'object' && value !== null && !Array.isArray(value));
  return value as Fields;
}

function list(value: unknown): Fields[] {
  expect(Array.isArray(value));
  return value.map(fields);
}

function text(value: unknown): string {
  expect(typeof value === 'string');
  return value;
}

function textOrNull(value: unknown): string | null {
  return value === null ? null : text(value);
}

function id(value: unknown): string {
  expect(isVisitId(value));
  return value;
}

function idOrNull(value: unknown): string | null {
  return value === null ? null : id(value);
}

function yesNo(value: unknown): boolean {
  expect(typeof value === 'boolean');
  return value;
}

function number(value: unknown): number {
  expect(typeof value === 'number' && Number.isFinite(value));
  return value;
}

function count(value: unknown): number {
  const found = number(value);
  expect(Number.isInteger(found) && found >= 0);
  return found;
}

function time(value: unknown): number {
  const ms = readTime(value);
  expect(ms !== null);
  return ms;
}

function timeOrNull(value: unknown): number | null {
  return value === null ? null : time(value);
}

// Is there a time at all? For a check-in or check-out on the day list, which
// shows only that it happened. The database takes any time a phone sends, also
// one in the year 12027: that must never hide the whole day.
function isRecorded(value: unknown): boolean {
  expect(value === null || (typeof value === 'string' && value !== ''));
  return value !== null;
}

function zone(value: unknown): string {
  expect(isRealZone(value));
  return value;
}

function orNull<T>(read: () => T): T | null {
  try {
    return read();
  } catch (error) {
    if (error instanceof UnexpectedAnswer) return null;
    throw error;
  }
}

// --- The state of a visit ----------------------------------------------------------------

type Progress = {
  end: number;
  cancelled: boolean;
  checkedIn: boolean;
  checkedOut: boolean;
};

// The phone's rule (mobile/src/lib/visits/visit-rules.ts), in the same order.
// `now` is the laptop's clock when the answer arrived.
export function visitState(visit: Progress, now: number): VisitState {
  if (visit.cancelled) return 'cancelled';
  if (visit.checkedOut) return 'finished';
  if (visit.checkedIn) return 'checked_in';
  return now > visit.end ? 'no_check_in' : 'not_started';
}

// --- The day list ----------------------------------------------------------------------------

export type DayVisit = {
  id: string;
  clientName: string;
  assignedName: string | null;
  start: number;
  end: number;
  state: VisitState;
  done: number;
  notDone: number;
  unanswered: number;
  notes: number;
};

export type DayView = { day: string; zone: string; visits: DayVisit[] };

// `asked` is the day in the page address, or null when the server chose today.
// An answer about another day than the one asked for is refused.
export function readDay(answer: unknown, asked: string | null, now: number): DayView | null {
  return orNull(() => {
    const all = fields(answer);
    const day = all.from;
    expect(isRealDay(day) && all.days === 1);
    expect(asked === null || day === asked);
    return {
      day,
      zone: zone(all.time_zone),
      visits: list(all.visits).map((row) => {
        const start = time(row.planned_start);
        const end = time(row.planned_end);
        expect(end > start);
        return {
          id: id(row.visit_id),
          clientName: text(row.client_name),
          assignedName: textOrNull(row.assigned_name),
          start,
          end,
          state: visitState(
            {
              end,
              cancelled: timeOrNull(row.cancelled_at) !== null,
              checkedIn: isRecorded(row.check_in_at),
              checkedOut: isRecorded(row.check_out_at),
            },
            now,
          ),
          done: count(row.tasks_done),
          notDone: count(row.tasks_not_done),
          unanswered: count(row.tasks_unanswered),
          notes: count(row.notes),
        };
      }),
    };
  });
}

// --- One visit ----------------------------------------------------------------------------------

// Who recorded something, when, and when it arrived if that is worth showing.
type Recorded = {
  authorName: string | null;
  at: number;
  arrivedAt: number | null;
  lateEntry: boolean;
};

export type VisitEvent = Recorded & {
  // reason: why there is no location; null when an older app did not say.
  location: { found: true; accuracyM: number | null } | { found: false; reason: string | null };
  testLocation: boolean;
};

export type Answer = Recorded & { id: string; words: string };

export type VisitTask = {
  id: string;
  label: string;
  withdrawn: boolean;
  current: Answer | null;
  earlier: Answer[];
};

type NoteText = Recorded & { id: string; body: string };

export type VisitNote = NoteText & { earlier: NoteText[] };

export type VisitView = {
  id: string;
  zone: string;
  state: VisitState;
  clientName: string;
  preferredName: string | null;
  assignedName: string | null;
  start: number;
  end: number;
  addedByName: string | null;
  addedAt: number;
  // Added after its planned start: the page always says so, by the server's own
  // times (the owner's decision, 31 Dec 2026).
  addedLate: boolean;
  cancelled: { at: number; byName: string | null; reason: string } | null;
  checkIn: VisitEvent | null;
  checkOut: VisitEvent | null;
  differentPhones: boolean;
  taskGroups: { area: Area; tasks: VisitTask[] }[];
  notes: VisitNote[];
};

export function arrivedAt(occurred: number, received: number): number | null {
  return Math.abs(received - occurred) > ARRIVED_LATER_MS ? received : null;
}

function readRecorded(row: Fields): Recorded {
  const at = time(row.occurred_at);
  return {
    authorName: textOrNull(row.author_name),
    at,
    arrivedAt: arrivedAt(at, time(row.received_at)),
    lateEntry: yesNo(row.late_entry),
  };
}

function readEvent(row: Fields): VisitEvent {
  const mock = row.is_mock;
  expect(mock === null || typeof mock === 'boolean');
  const reason = textOrNull(row.location_reason);
  let location: VisitEvent['location'];
  if (yesNo(row.location_unavailable)) {
    expect(row.latitude === null && row.longitude === null);
    location = { found: false, reason };
  } else {
    // Checked, then dropped: no coordinates on the screens (Phase 2).
    number(row.latitude);
    number(row.longitude);
    location = { found: true, accuracyM: row.accuracy_m === null ? null : number(row.accuracy_m) };
  }
  return { ...readRecorded(row), location, testLocation: mock === true };
}

function readEvents(value: unknown): Pick<VisitView, 'checkIn' | 'checkOut' | 'differentPhones'> {
  const rows = list(value);
  const only = (kind: string): Fields | null => {
    const found = rows.filter((row) => row.kind === kind);
    expect(found.length <= 1);
    return found[0] ?? null;
  };
  const checkIn = only('check_in');
  const checkOut = only('check_out');
  // Nothing of another kind may be left out in silence.
  expect(rows.length === (checkIn ? 1 : 0) + (checkOut ? 1 : 0));
  const phoneIn = checkIn && idOrNull(checkIn.device_id);
  const phoneOut = checkOut && idOrNull(checkOut.device_id);
  return {
    checkIn: checkIn && readEvent(checkIn),
    checkOut: checkOut && readEvent(checkOut),
    differentPhones: phoneIn !== null && phoneOut !== null && phoneIn !== phoneOut,
  };
}

function readTask(row: Fields): VisitTask {
  const answers = list(row.answers).map((answer) => {
    const reason = textOrNull(answer.reason);
    // The database's own rule: a reason exactly when it was not done.
    expect(
      (answer.outcome === 'done' && reason === null) ||
        (answer.outcome === 'not_done' && reason !== null),
    );
    return {
      isCurrent: yesNo(answer.is_current),
      shown: {
        ...readRecorded(answer),
        id: id(answer.id),
        words: answerWords(text(answer.outcome), reason),
      },
    };
  });
  const current = answers.filter((answer) => answer.isCurrent);
  // An answered task has exactly one answer that counts.
  expect(current.length === (answers.length === 0 ? 0 : 1));
  return {
    id: id(row.id),
    label: text(row.label),
    withdrawn: timeOrNull(row.withdrawn_at) !== null,
    current: current[0]?.shown ?? null,
    earlier: answers.filter((answer) => !answer.isCurrent).map((answer) => answer.shown),
  };
}

// By care area in the care plan's order; inside an area the server's order.
function readTaskGroups(value: unknown): VisitView['taskGroups'] {
  const tasks = list(value).map((row) => ({ area: areaOf(text(row.area)), task: readTask(row) }));
  return AREAS.map((area) => ({
    area,
    tasks: tasks.filter((found) => found.area === area).map((found) => found.task),
  })).filter((group) => group.tasks.length > 0);
}

// The current notes, newest first, each with the versions it replaced. Two
// notes may correct the same one: it is then shown under both.
function readNotes(value: unknown): VisitNote[] {
  const all = new Map(
    list(value).map((row) => [
      id(row.id),
      {
        isCurrent: yesNo(row.is_current),
        corrects: idOrNull(row.corrects),
        shown: { ...readRecorded(row), id: id(row.id), body: text(row.body) },
      },
    ]),
  );
  const placed = new Set<string>();
  const notes: VisitNote[] = [];
  for (const note of all.values()) {
    if (!note.isCurrent) continue;
    placed.add(note.shown.id);
    const earlier: NoteText[] = [];
    let before = note.corrects;
    while (before !== null) {
      const found = all.get(before);
      // Longer than all notes together would be a circle.
      expect(found !== undefined && !found.isCurrent && earlier.length < all.size);
      earlier.push(found.shown);
      placed.add(found.shown.id);
      before = found.corrects;
    }
    notes.push({ ...note.shown, earlier });
  }
  // A note that has no place on the screen must not disappear in silence.
  expect(placed.size === all.size && all.size === list(value).length);
  return notes;
}

function readCancelled(visit: Fields): VisitView['cancelled'] {
  const at = timeOrNull(visit.cancelled_at);
  if (at === null) {
    expect(visit.cancel_reason === null);
    return null;
  }
  return { at, byName: textOrNull(visit.cancelled_by_name), reason: text(visit.cancel_reason) };
}

// `asked` is the visit id in the page address.
export function readVisit(answer: unknown, asked: string, now: number): VisitView | null {
  return orNull(() => {
    const all = fields(answer);
    const visit = fields(all.visit);
    const client = fields(all.client);
    const found = id(visit.id);
    expect(found.toLowerCase() === asked.toLowerCase());
    const start = time(visit.planned_start);
    const end = time(visit.planned_end);
    expect(end > start);
    const addedAt = time(visit.created_at);
    const cancelled = readCancelled(visit);
    const events = readEvents(all.events);
    return {
      id: found,
      zone: zone(all.time_zone),
      state: visitState(
        {
          end,
          cancelled: cancelled !== null,
          checkedIn: events.checkIn !== null,
          checkedOut: events.checkOut !== null,
        },
        now,
      ),
      clientName: text(client.display_name),
      preferredName: textOrNull(client.preferred_name),
      assignedName: textOrNull(visit.assigned_name),
      start,
      end,
      addedByName: textOrNull(visit.created_by_name),
      addedAt,
      addedLate: addedAt > start,
      cancelled,
      ...events,
      taskGroups: readTaskGroups(all.tasks),
      notes: readNotes(all.notes),
    };
  });
}
