// What an answer of the server means (Task 19b).
//
// Every call ends in exactly one of these, and each has its own words, so that
// a refusal or an error can never look like "no visits". The server's own text
// is used only to look up OUR words (words.ts); it is never passed on, because
// it could hold a client's data.
//
// Pure: manager-api.ts makes the calls. Tested in web/tests/call-result.test.ts.

import type { TurnAway } from './sign-in.ts';
import { ADD_VISIT_REFUSALS, addVisitRefusalWords, MESSAGES, readRefusalWords } from './words.ts';

// How a call ended, as manager-api.ts reports it.
export type Reply =
  // The server answered. error: Supabase's error code and text, if any.
  | { kind: 'answered'; status: number; data: unknown; error: { code: string; message: string } | null }
  // The call was sent, and no answer came.
  | { kind: 'no_connection' }
  | { kind: 'timed_out' }
  // The call was never sent, because the sign-in had to be renewed first.
  | { kind: 'not_sent'; why: 'no_connection' | 'sign_in_ended' };

// leave: why this person may not go on, or null. The page then clears itself
// and signs out (manager-api.ts).
export type Problem = {
  kind: 'refused' | 'sign_in_ended' | 'no_connection' | 'timed_out' | 'unknown';
  words: string;
  leave: TurnAway | null;
};

export type ReadResult<T> = { kind: 'data'; data: T } | Problem;

export type AddResult =
  | { kind: 'added'; visitId: string }
  // For certain nothing was added.
  | { kind: 'not_added'; words: string; leave: TurnAway | null }
  // It may or may not have been added.
  | { kind: 'unknown'; words: string };

const SIGN_IN_ENDED: Problem = {
  kind: 'sign_in_ended',
  words: MESSAGES.signInEnded,
  leave: 'ended',
};

// The texts that speak about the person, not about what they asked for.
const ABOUT_THE_PERSON = new Map<string, TurnAway>([
  [MESSAGES.signInEnded, 'ended'],
  [MESSAGES.notActive, 'not_active'],
  [MESSAGES.notForCarers, 'not_for_carers'],
  [MESSAGES.accessChanged, 'access_changed'],
]);

const leaveFor = (words: string) => ABOUT_THE_PERSON.get(words) ?? null;

// Postgres gives this code to every "raise exception" of our functions.
const RAISED = 'P0001';

function problem(kind: 'no_connection' | 'timed_out' | 'unknown'): Problem {
  const words = {
    no_connection: MESSAGES.noConnection,
    timed_out: MESSAGES.timedOut,
    unknown: MESSAGES.readFailed,
  };
  return { kind, words: words[kind], leave: null };
}

const isGood = (status: number) => status >= 200 && status < 300;

// `read` checks the shape and gives null for an answer it does not understand
// (visit-view.ts). That is an error, never an empty answer.
export function readResult<T>(reply: Reply, read: (data: unknown) => T | null): ReadResult<T> {
  if (reply.kind === 'not_sent') {
    return reply.why === 'sign_in_ended' ? SIGN_IN_ENDED : problem('no_connection');
  }
  if (reply.kind !== 'answered') return problem(reply.kind);

  // 401: the sign-in was not accepted, so our function never ran.
  if (reply.status === 401) return SIGN_IN_ENDED;
  if (reply.error) {
    const words = reply.error.code === RAISED ? readRefusalWords(reply.error.message) : null;
    if (words === null) return problem('unknown');
    if (words === MESSAGES.signInEnded) return SIGN_IN_ENDED;
    return { kind: 'refused', words, leave: leaveFor(words) };
  }
  const data = isGood(reply.status) ? read(reply.data) : null;
  return data === null ? problem('unknown') : { kind: 'data', data };
}

const NOT_KNOWN: AddResult = { kind: 'unknown', words: MESSAGES.addUnknown };

// "Nothing was added" is said only for a refusal on our list. Everything else
// that could have reached the database is "We do not know".
export function addResult(reply: Reply, readId: (data: unknown) => string | null): AddResult {
  if (reply.kind === 'not_sent') {
    return reply.why === 'sign_in_ended'
      ? { kind: 'not_added', words: MESSAGES.signInEnded, leave: 'ended' }
      : { kind: 'not_added', words: MESSAGES.noConnection, leave: null };
  }
  if (reply.kind !== 'answered') return NOT_KNOWN;
  if (reply.status === 401) return { kind: 'not_added', words: MESSAGES.signInEnded, leave: 'ended' };
  if (reply.error) {
    const { code, message } = reply.error;
    const words = code === RAISED ? addVisitRefusalWords(message) : null;
    if (words === null) return NOT_KNOWN;
    return { kind: 'not_added', words, leave: leaveFor(ADD_VISIT_REFUSALS[message]) };
  }
  const visitId = isGood(reply.status) ? readId(reply.data) : null;
  return visitId === null ? NOT_KNOWN : { kind: 'added', visitId };
}
