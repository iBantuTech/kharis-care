// Every word on the manager screens (Task 19b).
//
// The states, care areas and reasons are the phone's words (mobile/src/lib/
// visits): a manager and a carer on the telephone must read the same word.
// The refusals are the server's texts, letter for letter
// (backend/docs/manager-reads.md and visits.md), each with the words we show.
//
// A server text that is not on these lists is NEVER shown: it could hold a
// client's data. The caller then shows readFailed or addUnknown.
//
// Pure: no network, no screen. Tested in web/tests/words.test.ts.

// The value for a code, or undefined. Own keys only, so that a code such as
// "constructor" finds nothing.
function find(list: Readonly<Record<string, string>>, code: string | null): string | undefined {
  return code !== null && Object.hasOwn(list, code) ? list[code] : undefined;
}

// --- The state of a visit ----------------------------------------------------

export type VisitState = 'not_started' | 'checked_in' | 'finished' | 'no_check_in' | 'cancelled';

export const VISIT_STATE_WORDS: Record<VisitState, string> = {
  not_started: 'Not started yet',
  checked_in: 'Checked in',
  finished: 'Finished',
  no_check_in: 'No check-in recorded',
  cancelled: 'Cancelled',
};

// --- The day list ---------------------------------------------------------------

// "3 done, 1 not done, 2 not answered". Only what there is.
export function tasksWords(done: number, notDone: number, unanswered: number): string {
  const parts = [
    [done, 'done'],
    [notDone, 'not done'],
    [unanswered, 'not answered'],
  ].filter(([count]) => count !== 0);
  return parts.length === 0 ? 'No tasks' : parts.map((part) => part.join(' ')).join(', ');
}

export function notesWords(count: number): string {
  if (count === 0) return 'No notes';
  return count === 1 ? '1 note' : `${count} notes`;
}

// clock: in the agency's time. zone: "Europe/London".
export function updatedWords(clock: string, zone: string): string {
  return `Updated at ${clock}. All times are in the agency's time zone (${zone}).`;
}

// --- Care tasks ----------------------------------------------------------------

// In the order of the old paper care plan, as on the phone.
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

// An area this app does not know: "other", so the task is still shown.
export function areaOf(code: string | null): Area {
  return (AREAS as readonly string[]).includes(code ?? '') ? (code as Area) : 'other';
}

export const REASON_WORDS = {
  client_declined: 'Client said no',
  client_unwell: 'Client was unwell',
  client_unavailable: 'Client was not there',
  not_needed_today: 'Not needed today',
  could_not_complete: 'Could not finish it',
  other: 'Another reason',
};

// "Done", or "Not done: Client said no".
export function answerWords(outcome: string | null, reason: string | null): string {
  if (outcome === 'done') return 'Done';
  return `Not done: ${find(REASON_WORDS, reason) ?? REASON_WORDS.other}`;
}

// --- Check-in and check-out ------------------------------------------------------

export const NO_LOCATION_WORDS = {
  permission_denied: 'the app was not allowed to use it',
  location_off: 'it was switched off on the phone',
  timed_out: 'the phone did not find it in time',
  no_provider: 'the phone could not give one',
  other: 'another reason',
};

// An older app sends no reason: then only "No location".
export function noLocationWords(reason: string | null): string {
  if (reason === null) return 'No location';
  return `No location: ${find(NO_LOCATION_WORDS, reason) ?? NO_LOCATION_WORDS.other}`;
}

export function locationWords(accuracyM: number | null): string {
  if (accuracyM === null) return 'Location recorded';
  return `Location recorded, accuracy about ${Math.max(1, Math.round(accuracyM))} m`;
}

// --- Who and when --------------------------------------------------------------------

// when: "09:05", or "09:05 on Wed 30 Dec 2026".
export function byWords(name: string | null, when: string): string {
  return `${name ?? MESSAGES.noName}, ${when}`;
}

// The phone was offline, or its clock is wrong.
export function arrivedWords(when: string): string {
  return `Arrived at ${when}`;
}

export function earlierWords(count: number, what: 'answer' | 'version'): string {
  return `${count} earlier ${what}${count === 1 ? '' : 's'}`;
}

// --- Cancelled visits ----------------------------------------------------------------

export const CANCEL_REASON_WORDS = {
  client_cancelled: 'Client cancelled',
  client_unavailable: 'Client not available',
  staff_unavailable: 'Staff not available',
  created_in_error: 'Created by mistake',
  other: 'Another reason',
};

export function cancelReasonWords(code: string | null): string {
  return find(CANCEL_REASON_WORDS, code) ?? CANCEL_REASON_WORDS.other;
}

// --- Adding a visit ----------------------------------------------------------------------

// day: "Sun 28 Mar 2027". clock: "01:30". The clocks in the UK change at night
// on two Sundays a year.
export function noSuchTimeWords(clock: string, day: string): string {
  return `${clock} does not exist on ${day}, because the clocks go forward. Choose another time.`;
}

export function whichTimeWords(clock: string, day: string): string {
  return `${clock} happens twice on ${day}, because the clocks go back. Which one?`;
}

export function firstOrSecondWords(clock: string): { first: string; second: string } {
  return { first: `The first ${clock}`, second: `The second ${clock}` };
}

// The same, inside the plan in words: "the first 01:45 to the second 01:15".
export function theFirstOrSecondWords(which: 'first' | 'second', clock: string): string {
  return `the ${which} ${clock}`;
}

// The whole plan in words. times: "Thu 31 Dec 2026, 09:00 to 10:00, UK time".
export function planWords(client: string | null, person: string | null, times: string): string {
  return `${client ?? MESSAGES.noName} with ${person ?? MESSAGES.noName}. ${times}`;
}

// --- Texts of our own ------------------------------------------------------------------

export const MESSAGES = {
  // Only for a good answer with an empty list.
  noVisits: 'No visits on this day.',

  // Reading.
  noConnection:
    'We could not reach the server. Nothing was changed. ' +
    'Check your internet connection, then try again.',
  timedOut:
    'The server took too long to answer. Nothing was changed. ' +
    'Please wait a minute, then try again.',
  readFailed:
    'Something went wrong. Nothing was changed. ' +
    'Please try again. If it keeps happening, contact your manager.',

  // A page address that was changed by hand or damaged. No call is made.
  wrongDay: "This is not a real date. Go to today's visits.",
  wrongVisit: 'This visit address is not right. Open the visit from the list.',

  // The 30 minutes without activity.
  idleWarning: 'You will be signed out in 1 minute. Anything you have not saved will be lost.',
  idleStay: 'Stay signed in',
  idleEnded:
    'You were signed out after 30 minutes without activity. ' +
    'If you were adding a visit, check the list first.',

  // A page crashed. We do not know what was going on, so never "nothing was
  // changed".
  pageBroken:
    'Something went wrong on this page. If you were adding a visit, check the list first. ' +
    'If it keeps happening, contact your manager.',

  // After a sign-out that somebody asked for.
  signedOut: 'You are signed out.',
  // A visit was on its way when the sign-in ended.
  checkTheList: 'If you were adding a visit, check the list first.',

  // A member of staff without a name in the database.
  noName: 'Name not recorded',

  // One visit.
  notRecorded: 'Not recorded',
  notAnswered: 'Not answered',
  noLongerNeeded: 'No longer needed',

  // Quiet lines on a visit.
  // Beside "Assigned at", when that is later than the planned start.
  addedLate: 'Added after the visit should have started.',
  testLocation: 'The phone reported a test location.',
  twoPhones: 'Check-in and check-out came from different phones.',
  lateEntry: "Added late by a manager's decision.",

  // Adding a visit, when the result is not certain.
  addUnknown: 'We do not know if the visit was added. Refresh the list before you try again.',

  chooseClient: 'Choose a client.',
  choosePerson: 'Choose who does the visit.',
  chooseDay: 'Choose a date.',
  chooseTimes: 'Choose a start and an end time.',
  sameTimes: 'The end must be different from the start.',
  tooLong: 'A visit can be at most 24 hours long.',
  noClients: 'There is no client you can add a visit for.',
  noPeople: 'There is nobody you can give a visit to.',
  inThePast:
    'This is in the past. Add it anyway? The visit will show that it was added late.',
  sending: 'Adding the visit...',
  // Never "one visit": a browser can send a question twice by itself.
  added: 'The visit was added.',
  // Beside the result, when that day's list is already on the screen.
  pressRefresh: 'Press Refresh to see the list as it is now.',
  formClosed: 'This form is closed. Open the day in the list before you add a visit again.',
  addAnyway: 'Add it anyway',
  goBack: 'Go back',

  // Signing in, and who may come in.
  wrongEmailOrPassword: 'The email or password is not right.',
  tooManyTries: 'Too many tries. Please wait a few minutes and try again.',
  signInNoConnection:
    'We could not reach the server. Check your internet connection and try again.',
  signInEnded: 'Your sign-in has ended. Please sign in again.',
  // Storage refused, or no lock between tabs.
  browserUnusable:
    'This browser cannot keep you signed in. ' +
    'Please use a current version of Chrome or Edge, not in a private window.',
  accessChanged: 'Your access has changed. Please sign in again.',
  notActive: 'This account is not active in an agency.',
  notForCarers: 'The dashboard is for managers. Please use the app.',
  dashboardOff:
    'Your role does not have access to the dashboard. ' +
    'If you need it, please contact your manager.',
  // No answer came back: most likely the internet connection.
  notCheckedNoConnection:
    'We could not check your access. Check your internet connection, then try again.',
  // The server was too slow or gave an error.
  notChecked:
    'We could not check your access. Please wait a minute, then try again. ' +
    'If it keeps happening, contact your manager.',
};

// --- Refusals of the server ----------------------------------------------------------------

// list_visits, read_visit and list_clients_to_schedule.
export const READ_REFUSALS: Readonly<Record<string, string>> = {
  'You must be signed in to see care records': MESSAGES.signInEnded,
  'You are not a member of an agency': MESSAGES.notActive,
  'Your role cannot see this': MESSAGES.notForCarers,
  'Your access changed while this request was running': MESSAGES.accessChanged,
  'You cannot see this visit': 'You cannot see this visit.',
  'Choose 1 to 7 days': 'Choose 1 to 7 days.',
  'Choose a real date': 'Choose a real date.',
  'Choose fewer days': 'There are too many visits to show.',
  'Too many clients for one list': 'There are too many clients to show.',
};

// add_visit. Each of these means for certain that nothing was added.
export const ADD_VISIT_REFUSALS: Readonly<Record<string, string>> = {
  'You must be signed in to schedule a visit': MESSAGES.signInEnded,
  'You are not a member of an agency': MESSAGES.notActive,
  'Your role cannot schedule visits': MESSAGES.notForCarers,
  'Your access changed while this request was running': MESSAGES.accessChanged,
  'A client is required': MESSAGES.chooseClient,
  'Someone must be assigned to the visit': MESSAGES.choosePerson,
  'A start and end time are required': MESSAGES.chooseTimes,
  'A visit must end after it starts': 'The visit must end after it starts.',
  'A visit can be at most 24 hours long': MESSAGES.tooLong,
  'You cannot schedule visits for this client': 'You cannot add visits for this client.',
  'Visits can only be scheduled for an active client':
    'This client is not active, so no visit can be added.',
  'That person is not in your branch': 'That person is not in your team.',
  'That person is not active, so they cannot be given a visit':
    'That person is not active, so they cannot be given a visit.',
};

// The words for a refusal we know, or null.
export function readRefusalWords(serverText: string): string | null {
  return find(READ_REFUSALS, serverText) ?? null;
}

export function addVisitRefusalWords(serverText: string): string | null {
  const words = find(ADD_VISIT_REFUSALS, serverText);
  return words === undefined ? null : `${words} Nothing was added.`;
}
