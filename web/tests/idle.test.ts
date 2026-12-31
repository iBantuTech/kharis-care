// The 30 minutes without activity (Task 19b, lib/idle.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { afterActivity, type Clocks, idleState, newest, restored, savedForm } from '../lib/idle.ts';

const SECOND = 1000;
const MINUTE = 60 * SECOND;
const HOUR = 60 * MINUTE;

const LAST: Clocks = { wall: Date.parse('2026-12-30T09:00:00Z'), steady: 5 * MINUTE };

// `wall` and `steady`: how far each clock moved since the last activity.
const later = (wall: number, steady = wall): Clocks => ({
  wall: LAST.wall + wall,
  steady: LAST.steady + steady,
});

describe('awake', () => {
  it('warns at 29 minutes and ends at 30, to the millisecond', () => {
    assert.equal(idleState(LAST, later(0)), 'active');
    assert.equal(idleState(LAST, later(29 * MINUTE - 1)), 'active');
    assert.equal(idleState(LAST, later(29 * MINUTE)), 'warn');
    assert.equal(idleState(LAST, later(30 * MINUTE - 1)), 'warn');
    assert.equal(idleState(LAST, later(30 * MINUTE)), 'over');
    assert.equal(idleState(LAST, later(5 * HOUR)), 'over');
  });

  it('activity starts the 30 minutes again, also during the warning', () => {
    const now = later(29.5 * MINUTE);
    const last = afterActivity(LAST, now);
    assert.deepEqual(last, now);
    assert.ok(last);
    assert.equal(idleState(last, later(58 * MINUTE)), 'active');
  });
});

describe('after sleep', () => {
  it('ends when the laptop slept for an hour, whether or not the steady clock ran', () => {
    assert.equal(idleState(LAST, later(HOUR, 2 * SECOND)), 'over');
    assert.equal(idleState(LAST, later(HOUR, HOUR)), 'over');
  });

  it('the first click after waking does not rescue the sign-in', () => {
    assert.equal(afterActivity(LAST, later(HOUR, 2 * SECOND)), null);
    assert.equal(afterActivity(LAST, later(30 * MINUTE, 0)), null);
  });

  it('goes on after a short sleep', () => {
    assert.equal(idleState(LAST, later(10 * MINUTE, SECOND)), 'active');
  });
});

describe('a changed clock', () => {
  it('set back: never gives extra minutes', () => {
    assert.equal(idleState(LAST, later(30 * MINUTE - HOUR, 30 * MINUTE)), 'over');
    assert.equal(afterActivity(LAST, later(-HOUR, 10 * MINUTE)), null);
  });

  it('set back during sleep, when the steady clock stood still: over', () => {
    assert.equal(idleState(LAST, later(-HOUR, SECOND)), 'over');
  });

  it('a small correction by itself changes nothing', () => {
    assert.equal(idleState(LAST, later(10 * MINUTE - 20 * SECOND, 10 * MINUTE)), 'active');
    assert.equal(idleState(LAST, later(30 * MINUTE - 20 * SECOND, 30 * MINUTE)), 'over');
  });

  it('set forward: cannot be told from sleep, so it ends', () => {
    assert.equal(idleState(LAST, later(HOUR + MINUTE, MINUTE)), 'over');
  });

  it('times that are not numbers: over', () => {
    assert.equal(idleState(LAST, { wall: NaN, steady: 0 }), 'over');
    assert.equal(idleState({ wall: 0, steady: Infinity }, LAST), 'over');
  });
});

describe('after a page load', () => {
  // The steady clock starts at zero with the page.
  const load = (wall: number): Clocks => ({ wall: LAST.wall + wall, steady: 2 * SECOND });

  it('a browser refresh does not start the 30 minutes again', () => {
    const now = load(20 * MINUTE);
    const last = restored(savedForm(LAST), now);
    assert.ok(last);
    const after = (minutes: number): Clocks => ({
      wall: now.wall + minutes * MINUTE,
      steady: now.steady + minutes * MINUTE,
    });
    assert.equal(idleState(last, now), 'active');
    assert.equal(idleState(last, after(9)), 'warn');
    assert.equal(idleState(last, after(10)), 'over');
  });

  it('a closed tab that is opened again after 30 minutes is not signed in', () => {
    assert.equal(restored(savedForm(LAST), load(30 * MINUTE)), null);
    assert.equal(restored(savedForm(LAST), load(24 * HOUR)), null);
  });

  it('no time, a damaged time, or a time in the future: not signed in', () => {
    for (const saved of [null, '', 'abc', '-5', '1e3', 'NaN', '12 ', '9999999999999999']) {
      assert.equal(restored(saved, load(0)), null, String(saved));
    }
    assert.equal(restored(savedForm(LAST), load(-2 * MINUTE)), null);
    assert.ok(restored(savedForm(LAST), load(-20 * SECOND)));
  });
});

describe('several tabs, one 30 minutes', () => {
  // `minutes` after LAST, as another tab stored it.
  const stored = (minutes: number) => String(LAST.wall + minutes * MINUTE);

  it('the later activity counts, from this tab or another', () => {
    const now = later(40 * MINUTE);
    const last = newest(LAST, stored(25), now);
    assert.deepEqual(last, later(25 * MINUTE));
    assert.ok(last);
    assert.equal(idleState(last, now), 'active');
    assert.equal(idleState(last, later(54 * MINUTE)), 'warn');
    assert.equal(idleState(last, later(55 * MINUTE)), 'over');
    assert.equal(newest(LAST, stored(-1), later(MINUTE)), LAST);
  });

  it('ends when no tab was used for 30 minutes', () => {
    assert.equal(newest(LAST, stored(0), later(30 * MINUTE)), null);
    assert.equal(newest(LAST, stored(10), later(HOUR, SECOND)), null);
  });

  it('ends without a shared time, or with one that cannot be right', () => {
    const now = later(MINUTE);
    for (const saved of [null, '', 'soon', '-5', stored(3)]) {
      assert.equal(newest(LAST, saved, now), null, String(saved));
    }
  });

  it('a clock that was set back ends it, whatever another tab stored', () => {
    const now = later(5 * MINUTE, 20 * MINUTE);
    assert.equal(newest(LAST, stored(4), now), null);
    assert.equal(newest({ wall: NaN, steady: 0 }, stored(4), now), null);
  });

  it('a short sleep and a small correction change nothing', () => {
    assert.ok(newest(LAST, stored(4), later(10 * MINUTE, SECOND)));
    assert.ok(newest(LAST, stored(4), later(10 * MINUTE - 20 * SECOND, 10 * MINUTE)));
  });
});
