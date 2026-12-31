// The addresses of the manager screens (Task 19b, lib/addresses.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { addVisitAddress, dayAddress, dayInAddress, visitAddress } from '../lib/addresses.ts';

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
