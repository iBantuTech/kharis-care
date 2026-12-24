// The words a carer reads about one check-in or check-out (Task 17), and since
// Task 18c about one task answer or visit note: where it has got to, and why
// it was rejected.
//
// The four status words are the same as for notes (the owner's wording,
// 2026-12-16): see mobile/docs/held-notes.md. The reasons are the owner's
// words from backend/docs/visits.md.
//
// Pure. Tested in mobile/tests/event-words.test.ts.

import type { EventKind } from './visit-rules.ts';

export type EventStatus = 'waiting' | 'uploaded' | 'saved' | 'rejected';

export const EVENT_STATUS_WORDS: Record<EventStatus, string> = {
  waiting: 'Waiting to upload',
  uploaded: 'Uploaded, waiting for confirmation',
  saved: 'Saved',
  rejected: 'Rejected',
};

// Where an event has got to.
// - receivedAt: the server's time. Only the server's own copy has it, so it
//   beats everything, an old rejected copy included (someone accepted it).
// - rejected: this phone keeps a rejected copy.
// - waiting: the location is still being looked for, or the event is in the
//   upload queue, or we do not know yet. When in doubt pass true: an event
//   must never look uploaded when it is not.
export function eventStatus(event: {
  receivedAt: string | null;
  rejected: boolean;
  waiting: boolean;
}): EventStatus {
  if (event.receivedAt) return 'saved';
  if (event.rejected) return 'rejected';
  return event.waiting ? 'waiting' : 'uploaded';
}

export function kindWord(kind: EventKind): string {
  return kind === 'check_in' ? 'check-in' : 'check-out';
}

// Why an event was rejected. 'not_sent' is the phone's own: the server has no
// copy. A reason this app does not know gets the general text.
export function rejectedWords(kind: EventKind, reason: string | null): string {
  switch (reason) {
    case 'author_not_active':
      return 'Your account was not active when this arrived. Your manager will decide.';
    case 'access_changed':
      return 'Your access changed while this was being sent. Your manager will decide.';
    case 'agency_contained':
      return "Your agency's access is paused. This is kept safely.";
    case 'visit_not_assigned':
      return 'This visit is not on your list. Your manager will decide.';
    case 'already_recorded':
      return `This visit already has a ${kindWord(kind)}. Your manager will decide.`;
    case 'not_sent':
      return `This ${kindWord(kind)} could not be sent. It is still on this phone. Please tell your manager.`;
    default:
      return 'Something in this record was not right. Your manager will decide.';
  }
}

// --- Task answers and visit notes (Task 18c) ---------------------------------
//
// The same four status words and eventStatus() as above. The reasons are the
// same as for events (backend/docs/care-tasks.md, visit-notes.md); there is no
// "already recorded" for answers and notes.

export type RecordWord = 'answer' | 'note';

// Why an answer or a note was rejected. For a note on a visit that is "not on
// your list", the server may have kept it without its words (when it does not
// know the visit at all). The phone cannot tell which, so it always says that
// the words are here (the owner's decision, 2026-12-22).
export function rejectedRecordWords(what: RecordWord, reason: string | null): string {
  switch (reason) {
    case 'author_not_active':
      return 'Your account was not active when this arrived. Your manager will decide.';
    case 'access_changed':
      return 'Your access changed while this was being sent. Your manager will decide.';
    case 'agency_contained':
      return "Your agency's access is paused. This is kept safely.";
    case 'visit_not_assigned':
      return what === 'note'
        ? 'This visit is not on your list. Your manager will decide. ' +
            'Your words are kept on this phone; please tell your manager what you wrote.'
        : 'This visit is not on your list. Your manager will decide.';
    case 'not_sent':
      return `This ${what} could not be sent. It is still on this phone. Please tell your manager.`;
    default:
      return 'Something in this record was not right. Your manager will decide.';
  }
}
