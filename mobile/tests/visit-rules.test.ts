// Tests for src/lib/visits/visit-rules.ts. Run with: npm test
// Fake data only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  asksToCheckInFirst,
  betterFix,
  CHECK_IN_FIRST_NO,
  CHECK_IN_FIRST_QUESTION,
  CHECK_IN_FIRST_YES,
  distanceMetres,
  type EventKind,
  type Fix,
  isAwayFrom,
  isCheckOutOverdue,
  isGoodEnough,
  isInWindow,
  isNear,
  isRealPoint,
  isUsableFix,
  offersLateCheckIn,
  readNumber,
  readTime,
  VISIT_STATE_WORDS,
  visitState,
} from '../src/lib/visits/visit-rules.ts';

// The zone is fixed so the calendar-day tests give the same answer on every
// computer; London has the summer-time changes.
process.env.TZ = 'Europe/London';

const at = (iso: string) => Date.parse(iso);
const kinds = (...list: EventKind[]): ReadonlySet<EventKind> => new Set(list);

const visit = {
  planned_start: '2027-01-20 09:00:00Z',
  planned_end: '2027-01-20 10:00:00Z',
  cancelled_at: null,
};
const cancelled = { ...visit, cancelled_at: '2027-01-19 12:00:00Z' };

const BEFORE = at('2027-01-20T08:00:00Z');
const DURING = at('2027-01-20T09:30:00Z');
const AFTER = at('2027-01-20T10:00:01Z');

describe('reading what sync delivers', () => {
  test('the server and the phone write the same moment differently', () => {
    const expected = at('2027-01-20T09:00:00.123Z');
    assert.equal(readTime('2027-01-20 09:00:00.123456Z'), expected);
    assert.equal(readTime('2027-01-20 09:00:00.123456+00'), expected);
    assert.equal(readTime('2027-01-20T09:00:00.123Z'), expected);
    assert.equal(readTime('2027-01-20T11:00:00.123+02:00'), expected);
  });

  test('an empty or broken time is null', () => {
    for (const value of [null, undefined, '', 'infinity', 'not a time']) {
      assert.equal(readTime(value), null);
    }
  });

  test('numbers arrive as text; empty is null, never 0', () => {
    assert.equal(readNumber('51.500000'), 51.5);
    assert.equal(readNumber('-0.12'), -0.12);
    assert.equal(readNumber(0), 0);
    for (const value of [null, undefined, '', 'abc', NaN]) {
      assert.equal(readNumber(value), null);
    }
  });
});

describe('the state of a visit', () => {
  test('nothing recorded: not started until the planned end, then no check-in recorded', () => {
    assert.equal(visitState(visit, kinds(), BEFORE), 'not_started');
    assert.equal(visitState(visit, kinds(), DURING), 'not_started');
    assert.equal(visitState(visit, kinds(), at('2027-01-20T10:00:00Z')), 'not_started');
    assert.equal(visitState(visit, kinds(), AFTER), 'no_check_in');
  });

  test('a check-in, then a check-out, whatever the time', () => {
    assert.equal(visitState(visit, kinds('check_in'), BEFORE), 'checked_in');
    assert.equal(visitState(visit, kinds('check_in'), AFTER), 'checked_in');
    assert.equal(visitState(visit, kinds('check_in', 'check_out'), AFTER), 'finished');
  });

  test('a check-out without a check-in is finished', () => {
    assert.equal(visitState(visit, kinds('check_out'), DURING), 'finished');
  });

  test('cancelled wins, also when the care happened', () => {
    assert.equal(visitState(cancelled, kinds(), BEFORE), 'cancelled');
    assert.equal(visitState(cancelled, kinds('check_in', 'check_out'), AFTER), 'cancelled');
  });

  test('the words never judge the carer', () => {
    assert.equal(VISIT_STATE_WORDS.no_check_in, 'No check-in recorded');
    assert.doesNotMatch(Object.values(VISIT_STATE_WORDS).join(' '), /missed|late/i);
  });

  test('a visit with an unreadable time does not crash', () => {
    const broken = { planned_start: null, planned_end: 'x', cancelled_at: null };
    assert.equal(visitState(broken, kinds(), AFTER), 'not_started');
    assert.equal(isInWindow(null, AFTER), false);
    assert.equal(isCheckOutOverdue(broken, kinds('check_in'), AFTER), false);
  });
});

describe('"Not checked in. Check in now?"', () => {
  test('only after the start, with nothing recorded', () => {
    assert.equal(offersLateCheckIn(visit, kinds(), BEFORE), false);
    assert.equal(offersLateCheckIn(visit, kinds(), DURING), true);
    assert.equal(offersLateCheckIn(visit, kinds(), AFTER), true);
    assert.equal(offersLateCheckIn(visit, kinds('check_in'), DURING), false);
    assert.equal(offersLateCheckIn(visit, kinds('check_out'), DURING), false);
    assert.equal(offersLateCheckIn(cancelled, kinds(), DURING), false);
  });
});

describe('the list: 2 days back to 7 days forward', () => {
  test('whole calendar days, whatever the time now', () => {
    for (const now of ['2027-01-20T00:00:00Z', '2027-01-20T23:59:59Z'].map(at)) {
      assert.equal(isInWindow('2027-01-17 23:59:59Z', now), false);
      assert.equal(isInWindow('2027-01-18 00:00:00Z', now), true);
      assert.equal(isInWindow('2027-01-27 23:59:59Z', now), true);
      assert.equal(isInWindow('2027-01-28 00:00:00Z', now), false);
    }
  });

  test('the change to summer time (28 March 2027) does not move the edges', () => {
    const now = at('2027-03-27T12:00:00Z');
    // Local midnight at the end of 3 April is 23:00 UTC.
    assert.equal(isInWindow('2027-04-03 22:59:59Z', now), true);
    assert.equal(isInWindow('2027-04-03 23:00:00Z', now), false);
  });
});

describe('choosing a location', () => {
  const TAP = at('2027-01-20T09:00:00Z');
  const fix = (over: Partial<Fix> = {}): Fix => ({
    latitude: 51.5,
    longitude: -0.12,
    accuracy: 30,
    takenAt: TAP,
    ...over,
  });

  test('a location without a real accuracy is not used', () => {
    assert.equal(isUsableFix(fix(), TAP), true);
    assert.equal(isUsableFix(fix({ accuracy: 0 }), TAP), true);
    assert.equal(isUsableFix(fix({ accuracy: null }), TAP), false);
    assert.equal(isUsableFix(fix({ accuracy: -1 }), TAP), false);
    assert.equal(isUsableFix(fix({ accuracy: NaN }), TAP), false);
  });

  test('a location outside the world is not used', () => {
    assert.equal(isUsableFix(fix({ latitude: 91 }), TAP), false);
    assert.equal(isUsableFix(fix({ longitude: -181 }), TAP), false);
    assert.equal(isUsableFix(fix({ latitude: NaN }), TAP), false);
    assert.equal(isRealPoint({ latitude: null, longitude: -0.12 }), false);
    assert.equal(isRealPoint({ latitude: 0, longitude: 0 }), true);
  });

  test('one remembered from more than 10 seconds before the tap is not used', () => {
    assert.equal(isUsableFix(fix({ takenAt: TAP - 10_000 }), TAP), true);
    assert.equal(isUsableFix(fix({ takenAt: TAP - 10_001 }), TAP), false);
    assert.equal(isUsableFix(fix({ takenAt: TAP + 15_000 }), TAP), true);
  });

  test('the most exact one wins, not the latest', () => {
    const rough = fix({ accuracy: 80 });
    const exact = fix({ accuracy: 25 });
    assert.equal(betterFix(null, rough), rough);
    assert.equal(betterFix(rough, exact), exact);
    assert.equal(betterFix(exact, rough), exact);
    assert.equal(betterFix(exact, fix({ accuracy: 25 })), exact);
  });

  test('20 metres or better is good enough to stop', () => {
    assert.equal(isGoodEnough(fix({ accuracy: 20 })), true);
    assert.equal(isGoodEnough(fix({ accuracy: 20.1 })), false);
    assert.equal(isGoodEnough(fix({ accuracy: null })), false);
  });
});

describe('distance from the client', () => {
  const client = { latitude: 51.5, longitude: -0.12 };
  // One metre north is about 1 / 111,195 of a degree.
  const north = (metres: number, accuracy: number | null = 10): Fix => ({
    latitude: client.latitude + metres / 111_195,
    longitude: client.longitude,
    accuracy,
    takenAt: 0,
  });

  test('known distances', () => {
    assert.equal(distanceMetres(client, client), 0);
    assert.ok(Math.abs(distanceMetres(client, north(200)) - 200) < 0.1);
    // London to Paris, city centres: about 344 km.
    const paris = { latitude: 48.8566, longitude: 2.3522 };
    const km = distanceMetres({ latitude: 51.5074, longitude: -0.1278 }, paris) / 1000;
    assert.ok(km > 342 && km < 345, `${km} km`);
  });

  test('away: more than 500 m even if the location is wrong by its accuracy', () => {
    assert.equal(isAwayFrom(north(515, 10), client), true);
    assert.equal(isAwayFrom(north(505, 10), client), false);
    assert.equal(isAwayFrom(north(1000, 900), client), false);
    assert.equal(isAwayFrom(north(5000, null), client), false);
  });

  test('near: within 500 m, and the location is not rougher than that', () => {
    assert.equal(isNear(north(490, 10), client), true);
    assert.equal(isNear(north(510, 10), client), false);
    assert.equal(isNear(north(0, 500), client), true);
    assert.equal(isNear(north(0, 501), client), false);
    assert.equal(isNear(north(0, null), client), false);
  });
});

describe('"Check out now?": is it time to look?', () => {
  const at30 = at('2027-01-20T10:30:00Z');

  test('only when more than 30 minutes past the planned end', () => {
    assert.equal(isCheckOutOverdue(visit, kinds('check_in'), at30), false);
    assert.equal(isCheckOutOverdue(visit, kinds('check_in'), at30 + 1), true);
  });

  test('only when checked in and not checked out', () => {
    assert.equal(isCheckOutOverdue(visit, kinds(), at30 + 1), false);
    assert.equal(isCheckOutOverdue(visit, kinds('check_out'), at30 + 1), false);
    assert.equal(isCheckOutOverdue(visit, kinds('check_in', 'check_out'), at30 + 1), false);
  });

  test('also for a visit cancelled after the check-in', () => {
    assert.equal(isCheckOutOverdue(cancelled, kinds('check_in'), at30 + 1), true);
  });
});

describe('"You have not checked in. Check in now?" after the first answer or note (Task 18c)', () => {
  test('the words', () => {
    assert.equal(CHECK_IN_FIRST_QUESTION, 'You have not checked in. Check in now?');
    assert.equal(CHECK_IN_FIRST_YES, 'Check in now');
    assert.equal(CHECK_IN_FIRST_NO, 'Not now');
  });

  test("today's visit with nothing recorded: asked at any time of the day", () => {
    for (const now of [BEFORE, DURING, AFTER, at('2027-01-20T23:30:00Z')]) {
      assert.equal(asksToCheckInFirst(visit, kinds(), now), true, new Date(now).toISOString());
    }
  });

  test('any check-in or check-out on the phone: not asked', () => {
    assert.equal(asksToCheckInFirst(visit, kinds('check_in'), DURING), false);
    assert.equal(asksToCheckInFirst(visit, kinds('check_out'), DURING), false);
  });

  test('a cancelled visit: not asked', () => {
    assert.equal(asksToCheckInFirst(cancelled, kinds(), DURING), false);
  });

  test('another day: not asked', () => {
    assert.equal(asksToCheckInFirst(visit, kinds(), at('2027-01-21T08:00:00Z')), false);
    assert.equal(asksToCheckInFirst(visit, kinds(), at('2027-01-19T20:00:00Z')), false);
  });

  test('a visit over midnight: asked on both days, not the day after', () => {
    const late = {
      planned_start: '2027-01-20 22:00:00Z',
      planned_end: '2027-01-21 01:00:00Z',
      cancelled_at: null,
    };
    assert.equal(asksToCheckInFirst(late, kinds(), at('2027-01-20T12:00:00Z')), true);
    assert.equal(asksToCheckInFirst(late, kinds(), at('2027-01-21T09:00:00Z')), true);
    assert.equal(asksToCheckInFirst(late, kinds(), at('2027-01-22T09:00:00Z')), false);
  });

  test('an unreadable start: not asked, no crash', () => {
    const broken = { planned_start: 'not a time', planned_end: null, cancelled_at: null };
    assert.equal(asksToCheckInFirst(broken, kinds(), DURING), false);
  });
});
