// What the server's answer to one uploaded record means: a probe note (Task
// 13b), a check-in or check-out (Task 17), a task answer or a visit note
// (Task 18c).
//
// The ONE place that knows the answers of the four upload doors,
// public.submit_probe_note, submit_visit_event, submit_task_result and
// submit_visit_note (see backend/docs/held-records.md, care-tasks.md and
// visit-notes.md). All four give the same four outcomes and the same errors.
// The errors all share the code P0001 and differ only by message, so the
// exact messages are listed here. When the server gets its own error codes,
// only this file changes.
//
// The server's "text removed" mark (a held answer or note whose visit it did
// not know) is inside its held copy, never in its answer, so this file cannot
// see it: see rejectedRecordWords() in lib/visits/event-words.ts.
//
// Pure: no database, no network, no logging. Never put a record's content or
// a server message in a result: the connector logs what is returned here.
// Tested in mobile/tests/upload-result.test.ts.

export type HeldReason =
  | 'author_not_active'
  | 'access_changed'
  | 'agency_contained'
  | 'invalid_record'
  // Visit events, task answers and visit notes:
  | 'visit_not_assigned'
  // Visit events only:
  | 'already_recorded';

export type UploadResult =
  // Filed on the server.
  | { kind: 'done'; outcome: 'stored' | 'duplicate' }
  // Safe on the server's held shelf. Stop sending it.
  | { kind: 'held'; reason: HeldReason; known: boolean }
  // Keep it in the queue and send it again.
  | { kind: 'retry' }
  // Refused for good: this phone has the only copy.
  // known is false for a refusal this file does not recognise.
  | { kind: 'not_sent'; known: boolean };

// The parts of a Supabase response this file looks at.
export type UploadResponse = {
  data: unknown;
  error: { code?: string; message?: string } | null;
  status: number;
};

const HELD_REASONS: readonly string[] = [
  'author_not_active',
  'access_changed',
  'agency_contained',
  'invalid_record',
  'visit_not_assigned',
  'already_recorded',
] satisfies HeldReason[];

// P0001, but sending again later can work.
const RETRY_MESSAGES: readonly string[] = [
  'Too many records are waiting for a decision; this one will be sent again later',
  'You must be signed in to send a record',
];

// P0001, and sending again can never work.
const NEVER_MESSAGES: readonly string[] = [
  'You are not a member of an agency',
  'You can only send records as yourself, in your own agency',
  'A record id is required',
  'This record is too large to send',
  'This record id is already in use',
];

const RAISED_BY_FUNCTION = 'P0001';

// Nothing is wrong with the record: a deadlock, or the server is not set up
// correctly (function missing, not callable, or its schema not exposed).
const RETRY_CODES: readonly string[] = [
  '40P01',
  '42501',
  '42883',
  'PGRST106',
  'PGRST202',
  'PGRST203',
];

// Status 0 means no response at all.
function isTemporaryStatus(status: number): boolean {
  return (
    status === 0 ||
    status >= 500 ||
    status === 401 ||
    status === 404 ||
    status === 408 ||
    status === 429
  );
}

function readAnswer(data: unknown): UploadResult {
  const answer = (data ?? {}) as { outcome?: unknown; reason_code?: unknown };
  if (answer.outcome === 'stored' || answer.outcome === 'duplicate') {
    return { kind: 'done', outcome: answer.outcome };
  }
  if (answer.outcome === 'held' || answer.outcome === 'already_held') {
    const reason = answer.reason_code;
    return typeof reason === 'string' && HELD_REASONS.includes(reason)
      ? { kind: 'held', reason: reason as HeldReason, known: true }
      : // A reason added later: held all the same, shown with the general text.
        { kind: 'held', reason: 'invalid_record', known: false };
  }
  // Not an answer from our function. Sending again is safe: a record that was
  // filed comes back as "duplicate".
  return { kind: 'retry' };
}

export function classifyUpload({ data, error, status }: UploadResponse): UploadResult {
  if (!error) return readAnswer(data);

  if (isTemporaryStatus(status)) return { kind: 'retry' };

  const code = error.code;
  // No code: the answer did not come from our server (for example a public
  // Wi-Fi sign-in page).
  if (!code || RETRY_CODES.includes(code)) return { kind: 'retry' };

  if (code === RAISED_BY_FUNCTION) {
    const message = error.message ?? '';
    if (RETRY_MESSAGES.includes(message)) return { kind: 'retry' };
    return { kind: 'not_sent', known: NEVER_MESSAGES.includes(message) };
  }

  // Class 22: a value the database could not read, such as a malformed id
  // or time. Anything else is a refusal we do not know. The phone keeps the
  // record either way.
  return { kind: 'not_sent', known: code.startsWith('22') };
}
