// The numbers behind the visit screens, all in one place (Task 17). The owner
// may change any of them; nothing else needs to change with them.
// What they do is explained in mobile/docs/visit-screens.md.

// --- The list ---------------------------------------------------------------

// Today's list: whole calendar days, by the phone's own clock and time zone.
export const DAYS_BACK = 2;
export const DAYS_FORWARD = 7;

// --- Finding the location at a check-in or check-out ------------------------

// The longest the phone looks for a location after the tap.
export const LOCATION_WAIT_MS = 20_000;

// Stop looking as soon as a location is this exact, or better.
export const GOOD_ACCURACY_M = 20;

// Phones may first hand over an old, remembered location. One from longer than
// this before the tap is ignored: the carer may have been somewhere else.
export const MAX_FIX_AGE_MS = 10_000;

// --- "Check out now?" when the app is opened again --------------------------

// Asked only when the planned end is more than this long ago...
export const CHECK_OUT_PROMPT_AFTER_MS = 30 * 60_000;

// ...and the phone is more than this far from the client. The same distance
// decides "last seen near". 500 is the owner's choice (2026-12-19).
export const NEAR_CLIENT_M = 500;

// --- Saving battery ---------------------------------------------------------

// While a visit is open, look for a location at most this often. After
// "Not now", "Check out now?" also waits at least this long.
export const LOCATION_CHECK_EVERY_MS = 5 * 60_000;

// --- Notes (Task 18c) ---------------------------------------------------------

// The server's limits for one note (backend/docs/visit-notes.md, "The byte
// rule"). Both must match the server exactly: never raise them here alone, or
// a note could be held as too long. The phone stops the typing at whichever
// comes first (note-rules.ts).

// Whole characters, as Postgres counts them: an emoji is one.
export const NOTE_MAX_CHARS = 1500;

// Bytes as the words are sent: UTF-8, written as JSON, without the two quote
// marks. A line break, quote mark or backslash counts two, an emoji four.
export const NOTE_MAX_BYTES = 3000;

// The draft of a note is saved on the phone this long after the last key
// press (and at once when the app goes to the background).
export const DRAFT_SAVE_DELAY_MS = 500;
