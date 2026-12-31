// The rules of the add-visit form (Task 19b): the choices it offers, and from
// what was typed to two exact moments, or a question, or a refusal in words.
//
// The day and times are the AGENCY's (its time zone comes from the server),
// never the laptop's. In the UK the clocks go forward on one night a year, so
// that 01:00 to 01:59 do not exist, and back on another, so that they happen
// twice. The form never guesses: it refuses the first and asks about the second.
//
// add_visit checks everything again. These rules are here for clear words.
//
// Pure. Tested in web/tests/add-visit-rules.test.ts.

import { addDays, isRealClock, isRealDay, isRealZone, momentsOf, shortDay } from './dates.ts';
import { isVisitId as isId } from './visit-view.ts';
import { MESSAGES, noSuchTimeWords, theFirstOrSecondWords, whichTimeWords } from './words.ts';

const LONGEST_MS = 24 * 60 * 60_000;

// --- The choices ----------------------------------------------------------------

export type Choice = { id: string; name: string | null };

type Row = Record<string, unknown>;

const isRow = (value: unknown): value is Row =>
  typeof value === 'object' && value !== null && !Array.isArray(value);

// The answer of list_clients_to_schedule, or null when it is not understood
// (then the form says so: never an empty list).
export function readClients(answer: unknown): Choice[] | null {
  if (!isRow(answer) || !Array.isArray(answer.clients)) return null;
  const choices: Choice[] = [];
  for (const row of answer.clients) {
    if (!isRow(row) || !isId(row.client_id) || typeof row.display_name !== 'string') return null;
    choices.push({ id: row.client_id, name: row.display_name });
  }
  return choices;
}

// The answer of my_team(): the caller and everybody below them. Only active
// people can be given a visit; the caller counts too.
// The caller is always in it, so nobody at all is not an answer: no access, or
// it got lost on the way.
export function readTeam(answer: unknown): Choice[] | null {
  if (!Array.isArray(answer) || answer.length === 0) return null;
  const choices: Choice[] = [];
  for (const row of answer) {
    if (!isRow(row) || !isId(row.membership_id) || typeof row.status !== 'string') return null;
    if (row.full_name !== null && typeof row.full_name !== 'string') return null;
    if (row.status === 'active') choices.push({ id: row.membership_id, name: row.full_name });
  }
  return choices;
}

// --- What was typed -----------------------------------------------------------------

// Which of the two, when a time happens twice. null: not asked yet.
export type Which = 'first' | 'second' | null;

export type Typed = {
  clientId: string;
  memberId: string;
  day: string;
  start: string;
  end: string;
  whichStart: Which;
  whichEnd: Which;
};

export type Checked =
  | { kind: 'refused'; words: string }
  | { kind: 'ask'; about: 'start' | 'end'; clock: string; words: string }
  // line: the whole plan in words, always shown before it is sent.
  | { kind: 'ready'; start: number; end: number; inThePast: boolean; line: string };

const refused = (words: string): Checked => ({ kind: 'refused', words });

function pick(moments: number[], which: Which): number | null {
  if (moments.length === 1) return moments[0];
  if (which === null) return null;
  return which === 'first' ? moments[0] : moments[1];
}

// "09:00", or "the second 01:15" for a time that happens twice that day.
function clockWords(moment: number, day: string, clock: string, zone: string): string {
  const both = momentsOf(day, clock, zone);
  if (both.length < 2) return clock;
  return theFirstOrSecondWords(moment === both[0] ? 'first' : 'second', clock);
}

export function zoneWords(zone: string): string {
  return zone === 'Europe/London' ? 'UK time' : `time in ${zone}`;
}

// The times only, so that the line can be shown before a client is chosen.
export function checkTimes(
  typed: Pick<Typed, 'day' | 'start' | 'end' | 'whichStart' | 'whichEnd'>,
  zone: string,
  now: number,
): Checked {
  if (!isRealDay(typed.day)) return refused(MESSAGES.chooseDay);
  if (!isRealClock(typed.start) || !isRealClock(typed.end)) return refused(MESSAGES.chooseTimes);
  if (!isRealZone(zone)) return refused(MESSAGES.readFailed);

  const starts = momentsOf(typed.day, typed.start, zone);
  if (starts.length === 0) return refused(noSuchTimeWords(typed.start, shortDay(typed.day)));
  const start = pick(starts, typed.whichStart);
  if (start === null) {
    const words = whichTimeWords(typed.start, shortDay(typed.day));
    return { kind: 'ask', about: 'start', clock: typed.start, words };
  }

  // The same time is no visit. Except from the first 01:30 to the second.
  if (typed.start === typed.end && (starts.length === 1 || start !== starts[0])) {
    return refused(MESSAGES.sameTimes);
  }

  // An end earlier on the clock is on the next day. Except on the night the
  // clocks go back: from the first 01:45 to the second 01:15 is half an hour.
  const after = (day: string) => momentsOf(day, typed.end, zone).filter((end) => end > start);
  const sameDay = after(typed.day);
  const endDay = typed.end > typed.start || sameDay.length > 0 ? typed.day : addDays(typed.day, 1);
  const ends = endDay === typed.day ? sameDay : after(endDay);
  if (ends.length === 0) return refused(noSuchTimeWords(typed.end, shortDay(endDay)));
  const end = pick(ends, typed.whichEnd);
  if (end === null) {
    const words = whichTimeWords(typed.end, shortDay(endDay));
    return { kind: 'ask', about: 'end', clock: typed.end, words };
  }
  // Real hours: that night is an hour longer than its clock times say.
  if (end - start > LONGEST_MS) return refused(MESSAGES.tooLong);

  const from = clockWords(start, typed.day, typed.start, zone);
  const to = clockWords(end, endDay, typed.end, zone);
  const line =
    endDay === typed.day
      ? `${shortDay(typed.day)}, ${from} to ${to}`
      : `${shortDay(typed.day)} ${from} to ${shortDay(endDay)} ${to}`;
  return {
    kind: 'ready',
    start,
    end,
    inThePast: start < now,
    line: `${line}, ${zoneWords(zone)}`,
  };
}

// The questions about a time that happens twice, also after they are answered,
// so that the answer can still be changed. null: nothing to ask.
export type Question = { clock: string; words: string };

export function questionsAbout(
  typed: Typed,
  zone: string,
): { start: Question | null; end: Question | null } {
  const ask = (about: 'start' | 'end', unanswered: Typed): Question | null => {
    const checked = checkTimes(unanswered, zone, 0);
    return checked.kind === 'ask' && checked.about === about
      ? { clock: checked.clock, words: checked.words }
      : null;
  };
  return {
    start: ask('start', { ...typed, whichStart: null }),
    end: ask('end', { ...typed, whichEnd: null }),
  };
}

// Something was typed or chosen. Another day or time forgets which of the two
// was meant: the answer belonged to the old one.
export function changed(typed: Typed, part: Partial<Typed>): Typed {
  const newTimes = 'day' in part || 'start' in part || 'end' in part;
  const forgotten = newTimes ? { whichStart: null, whichEnd: null } : {};
  // Another start can also change which end is meant.
  const newStart = 'whichStart' in part ? { whichEnd: null } : {};
  return { ...typed, ...forgotten, ...newStart, ...part };
}

export function checkForm(typed: Typed, zone: string, now: number): Checked {
  if (!isId(typed.clientId)) return refused(MESSAGES.chooseClient);
  if (!isId(typed.memberId)) return refused(MESSAGES.choosePerson);
  return checkTimes(typed, zone, now);
}
