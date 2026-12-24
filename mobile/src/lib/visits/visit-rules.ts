// The rules behind the visit screens (Task 17): what state a visit is in,
// which visits the list shows, which location to keep, and when to ask
// "Check out now?".
//
// Pure: no database, no network, no screen, no clock of its own (the time
// now is always passed in), so every rule is tested in
// mobile/tests/visit-rules.test.ts. The numbers live in constants.ts.
// Nothing here ever stops a carer: these rules only choose words and prompts.

import {
  CHECK_OUT_PROMPT_AFTER_MS,
  DAYS_BACK,
  DAYS_FORWARD,
  GOOD_ACCURACY_M,
  MAX_FIX_AGE_MS,
  NEAR_CLIENT_M,
} from './constants.ts';
import { daysFromToday } from './format.ts';

export type EventKind = 'check_in' | 'check_out';

// The parts of a visit these rules look at.
export type VisitPlan = {
  planned_start: string | null;
  planned_end: string | null;
  cancelled_at: string | null;
};

// --- Reading what sync delivers ----------------------------------------------

// A time as milliseconds, or null. The server's times arrive as text such as
// "2026-12-20 09:00:00.123456Z"; the phone's own have a "T". Both must work.
export function readTime(value: string | null | undefined): number | null {
  if (!value) return null;
  const iso = value
    .trim()
    .replace(' ', 'T')
    .replace(/(\.\d{3})\d+/, '$1')
    .replace(/([+-]\d{2})$/, '$1:00');
  const ms = Date.parse(iso);
  return Number.isNaN(ms) ? null : ms;
}

// A latitude, longitude or accuracy as a number, or null. They arrive as text.
export function readNumber(value: string | number | null | undefined): number | null {
  if (value === null || value === undefined || value === '') return null;
  const number = Number(value);
  return Number.isFinite(number) ? number : null;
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

// Worked out every time, never stored. `kinds` is every check-in and
// check-out this phone knows for the visit: saved, waiting and rejected ones
// alike (the owner's decision, 2026-12-19: a rejected check-in still counts,
// so the carer is not asked to check in twice).
export function visitState(
  visit: VisitPlan,
  kinds: ReadonlySet<EventKind>,
  now: number,
): VisitState {
  if (visit.cancelled_at) return 'cancelled';
  if (kinds.has('check_out')) return 'finished';
  if (kinds.has('check_in')) return 'checked_in';
  const end = readTime(visit.planned_end);
  return end !== null && now > end ? 'no_check_in' : 'not_started';
}

// The quiet line "Not checked in. Check in now?": the start has passed and
// nothing was recorded.
export function offersLateCheckIn(
  visit: VisitPlan,
  kinds: ReadonlySet<EventKind>,
  now: number,
): boolean {
  if (visit.cancelled_at || kinds.size > 0) return false;
  const start = readTime(visit.planned_start);
  return start !== null && now > start;
}

// --- "You have not checked in. Check in now?" (Task 18c) ---------------------

// Asked after the carer's first task answer or note on a visit, once the
// answer or note is already saved (the owner's decision, 2026-12-22). Never
// blocks: "Not now" goes on, and the screen does not ask again for that visit
// while the app stays open.
export const CHECK_IN_FIRST_QUESTION = 'You have not checked in. Check in now?';
export const CHECK_IN_FIRST_YES = 'Check in now';
export const CHECK_IN_FIRST_NO = 'Not now';

// Only for a visit planned for today (a visit over midnight counts on both
// days), not cancelled, with no check-in and no check-out on this phone. On
// another day "now" would be the wrong time for the check-in.
export function asksToCheckInFirst(
  visit: VisitPlan,
  kinds: ReadonlySet<EventKind>,
  now: number,
): boolean {
  if (visit.cancelled_at || kinds.size > 0) return false;
  const start = readTime(visit.planned_start);
  if (start === null) return false;
  const end = readTime(visit.planned_end) ?? start;
  return daysFromToday(start, now) <= 0 && daysFromToday(end, now) >= 0;
}

// --- The list ------------------------------------------------------------------

// Whole calendar days, by the phone's clock. Date handles the changes to and
// from summer time.
export function isInWindow(plannedStart: string | null, now: number): boolean {
  const start = readTime(plannedStart);
  if (start === null) return false;
  const today = new Date(now);
  const [year, month, day] = [today.getFullYear(), today.getMonth(), today.getDate()];
  const from = new Date(year, month, day - DAYS_BACK).getTime();
  const until = new Date(year, month, day + DAYS_FORWARD + 1).getTime();
  return start >= from && start < until;
}

// --- Locations -------------------------------------------------------------------

export type Point = { latitude: number; longitude: number };

// One location from the phone. accuracy: metres; takenAt: milliseconds.
export type Fix = Point & { accuracy: number | null; takenAt: number };

export function isRealPoint(point: {
  latitude: number | null;
  longitude: number | null;
}): point is Point {
  const { latitude, longitude } = point;
  return (
    latitude !== null &&
    longitude !== null &&
    Math.abs(latitude) <= 90 &&
    Math.abs(longitude) <= 180
  );
}

// May this location be used for something that happened at `since`?
// - Without an accuracy it is not a real location: iPhones mark a bad one
//   with a negative accuracy, which the location package turns into "none".
// - A remembered one from before `since` may be from another place.
export function isUsableFix(fix: Fix, since: number): boolean {
  return (
    isRealPoint(fix) &&
    fix.accuracy !== null &&
    fix.accuracy >= 0 &&
    fix.takenAt >= since - MAX_FIX_AGE_MS
  );
}

// The more exact of two usable locations. Equal: keep the first.
export function betterFix(best: Fix | null, next: Fix): Fix {
  if (!best) return next;
  return (next.accuracy ?? Infinity) < (best.accuracy ?? Infinity) ? next : best;
}

// Exact enough to stop looking.
export function isGoodEnough(fix: Fix): boolean {
  return fix.accuracy !== null && fix.accuracy <= GOOD_ACCURACY_M;
}

const EARTH_RADIUS_M = 6_371_000;

// Straight-line distance in metres (the haversine formula).
export function distanceMetres(a: Point, b: Point): number {
  const radians = (degrees: number) => (degrees * Math.PI) / 180;
  const halfLat = Math.sin(radians(b.latitude - a.latitude) / 2);
  const halfLng = Math.sin(radians(b.longitude - a.longitude) / 2);
  const h =
    halfLat * halfLat +
    Math.cos(radians(a.latitude)) * Math.cos(radians(b.latitude)) * halfLng * halfLng;
  return 2 * EARTH_RADIUS_M * Math.asin(Math.min(1, Math.sqrt(h)));
}

// Surely away: more than 500 m even if the location is wrong by its whole
// accuracy. A rough location never causes a prompt.
export function isAwayFrom(fix: Fix, client: Point): boolean {
  return distanceMetres(fix, client) - (fix.accuracy ?? Infinity) > NEAR_CLIENT_M;
}

// Near enough for "last seen near". A location rougher than 500 m says nothing.
export function isNear(fix: Fix, client: Point): boolean {
  return (
    (fix.accuracy ?? Infinity) <= NEAR_CLIENT_M && distanceMetres(fix, client) <= NEAR_CLIENT_M
  );
}

// --- "Check out now?" ---------------------------------------------------------------

// Is it time to look where the phone is? Checked in, not checked out, and the
// planned end is more than 30 minutes ago. Also for a visit cancelled after
// the check-in: the carer was there. The distance is then for isAwayFrom().
export function isCheckOutOverdue(
  visit: VisitPlan,
  kinds: ReadonlySet<EventKind>,
  now: number,
): boolean {
  if (!kinds.has('check_in') || kinds.has('check_out')) return false;
  const end = readTime(visit.planned_end);
  return end !== null && now - end > CHECK_OUT_PROMPT_AFTER_MS;
}
