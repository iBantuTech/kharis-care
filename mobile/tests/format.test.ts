// Tests for src/lib/visits/format.ts. Run with: npm test

import assert from 'node:assert/strict';
import { test } from 'node:test';

import {
  birthDate,
  clockTime,
  dayName,
  daysFromToday,
  timeRange,
} from '../src/lib/visits/format.ts';

// London has the summer-time changes.
process.env.TZ = 'Europe/London';

const at = (iso: string) => Date.parse(iso);

test('times use the 24-hour clock, in the phone\'s time zone', () => {
  assert.equal(clockTime(at('2027-01-20T09:05:00Z')), '09:05');
  assert.equal(clockTime(at('2027-07-20T13:05:00Z')), '14:05');
  assert.equal(clockTime(null), '--:--');
});

test('day names', () => {
  const now = at('2027-01-20T23:30:00Z');
  assert.equal(dayName(at('2027-01-20T00:00:00Z'), now), 'Today');
  assert.equal(dayName(at('2027-01-21T00:00:00Z'), now), 'Tomorrow');
  assert.equal(dayName(at('2027-01-19T23:59:00Z'), now), 'Yesterday');
  assert.equal(dayName(at('2027-01-22T09:00:00Z'), now), 'Fri 22 Jan');
});

test('the short day when summer time starts still counts as one day', () => {
  assert.equal(daysFromToday(at('2027-03-28T23:30:00Z'), at('2027-03-28T00:30:00Z')), 1);
  assert.equal(daysFromToday(at('2027-03-29T10:00:00Z'), at('2027-03-27T10:00:00Z')), 2);
});

test('a visit over midnight names the day it ends', () => {
  const start = at('2027-01-20T22:00:00Z');
  assert.equal(timeRange(start, at('2027-01-20T23:00:00Z')), '22:00 to 23:00');
  assert.equal(timeRange(start, at('2027-01-21T07:00:00Z')), '22:00 to 07:00 (Thu 21 Jan)');
});

test('a date of birth never moves by a day', () => {
  for (const zone of ['Europe/London', 'Africa/Harare', 'America/New_York']) {
    process.env.TZ = zone;
    assert.equal(birthDate('1940-01-31'), '31 Jan 1940');
  }
  process.env.TZ = 'Europe/London';
  assert.equal(birthDate(null), null);
  assert.equal(birthDate('nonsense'), null);
  assert.equal(birthDate('1940-13-01'), null);
});
