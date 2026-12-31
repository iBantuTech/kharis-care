// The addresses of the manager screens (Task 19b, lib/addresses.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  addVisitAddress,
  dayAddress,
  dayInAddress,
  dayToMoveTo,
  visitAddress,
} from '../lib/addresses.ts';

const search = (address: string) => new URL(address, 'http://localhost').search;

describe('the day in the address', () => {
  it('comes back as it was put in', () => {
    assert.equal(dayAddress('2026-12-31'), '/?day=2026-12-31');
    assert.equal(dayInAddress(search(dayAddress('2026-12-31'))), '2026-12-31');
  });

  it('no day means today', () => {
    assert.equal(dayAddress(null), '/');
    for (const none of ['', '?', '?left=idle', '?Day=2026-12-31']) {
      assert.equal(dayInAddress(none), null, none);
    }
  });

  it('a damaged day is not taken for today', () => {
    assert.equal(dayInAddress('?day='), '');
    assert.equal(dayInAddress('?day=yesterday'), 'yesterday');
  });
});

describe('previous day and next day', () => {
  const DAY = '2026-12-31';

  it('from the day in the address, also when the screen is still behind', () => {
    const behind = { asked: DAY, day: DAY };
    assert.equal(dayToMoveTo('?day=2027-01-01', behind, 1), '2027-01-02');
    assert.equal(dayToMoveTo('?day=2027-01-01', behind, -1), DAY);
  });

  it('pressed twice quickly: two days on, while the screen stands still', () => {
    const still = { asked: null, day: DAY };
    const once = dayToMoveTo('', still, 1);
    assert.equal(dayToMoveTo(search(dayAddress(once)), still, 1), '2027-01-02');
  });

  it("without a day in the address: from the server's today", () => {
    assert.equal(dayToMoveTo('', { asked: null, day: DAY }, 1), '2027-01-01');
    assert.equal(dayToMoveTo('', { asked: null, day: null }, 1), null);
  });

  it('right after "Today", while the screen still shows another day: nowhere', () => {
    assert.equal(dayToMoveTo('', { asked: '2027-03-10', day: '2027-03-10' }, 1), null);
  });

  it('not past the days that the server accepts, and not from a damaged day', () => {
    assert.equal(dayToMoveTo('?day=2100-12-30', { asked: null, day: null }, 1), '2100-12-31');
    assert.equal(dayToMoveTo('?day=2000-01-02', { asked: null, day: null }, -1), '2000-01-01');
    assert.equal(dayToMoveTo('?day=2100-12-31', { asked: null, day: null }, 1), null);
    assert.equal(dayToMoveTo('?day=2000-01-01', { asked: null, day: null }, -1), null);
    assert.equal(dayToMoveTo('?day=yesterday', { asked: null, day: DAY }, 1), null);
  });
});

it('the address of a visit holds its id and the day of the list, nothing else', () => {
  const id = '11111111-2222-4333-8444-555555555555';
  const address = visitAddress(id, '2026-12-31');
  assert.equal(address, `/visit/${id}?day=2026-12-31`);
  assert.equal(dayInAddress(search(address)), '2026-12-31');
});

it('the form gets the day of the list, or none', () => {
  assert.equal(addVisitAddress('2026-12-31'), '/add-visit?day=2026-12-31');
  assert.equal(dayInAddress(search(addVisitAddress('2026-12-31'))), '2026-12-31');
  assert.equal(addVisitAddress(null), '/add-visit');
});
