// Days and times in the agency's zone (Task 19b, lib/dates.ts).
//
// Every group runs three times, with the laptop in Harare, London and Los
// Angeles: the results must be the same.

import assert from 'node:assert/strict';
import { after, before, describe, it } from 'node:test';

import {
  addDays,
  clockBeside,
  clockIn,
  dayIn,
  isRealClock,
  isRealDay,
  isRealZone,
  longDay,
  momentsOf,
  readTime,
  shortDay,
  timeRange,
} from '../lib/dates.ts';

const UK = 'Europe/London';
const utc = (text: string) => Date.parse(text);
const asText = (moments: number[]) => moments.map((ms) => new Date(ms).toISOString());

// The laptop's zone, and its offset in January, which proves the zone was set.
const LAPTOPS: [string, number][] = [
  ['Africa/Harare', -120],
  ['Europe/London', 0],
  ['America/Los_Angeles', 480],
];

for (const [laptop, januaryOffset] of LAPTOPS) {
  describe(`with the laptop in ${laptop}`, () => {
    const own = process.env.TZ;
    before(() => {
      process.env.TZ = laptop;
    });
    after(() => {
      if (own === undefined) delete process.env.TZ;
      else process.env.TZ = own;
    });

    it('the laptop really is in that zone', () => {
      assert.equal(new Date(2027, 0, 15).getTimezoneOffset(), januaryOffset);
    });

    it('shows a moment in the agency\'s zone, in winter and in summer', () => {
      assert.equal(clockIn(utc('2027-01-15T09:05:00Z'), UK), '09:05');
      assert.equal(clockIn(utc('2027-07-15T09:05:00Z'), UK), '10:05');
      assert.equal(clockIn(utc('2027-01-15T00:00:00Z'), UK), '00:00');
      assert.equal(dayIn(utc('2027-07-15T23:30:00Z'), UK), '2027-07-16');
      assert.equal(dayIn(utc('2027-01-15T23:30:00Z'), UK), '2027-01-15');
    });

    it('turns an ordinary UK time into one moment', () => {
      assert.deepEqual(asText(momentsOf('2027-01-15', '09:00', UK)), ['2027-01-15T09:00:00.000Z']);
      assert.deepEqual(asText(momentsOf('2027-07-15', '09:00', UK)), ['2027-07-15T08:00:00.000Z']);
    });

    it('28 March 2027: the clocks go forward, 01:00 to 01:59 do not exist', () => {
      assert.deepEqual(asText(momentsOf('2027-03-28', '00:59', UK)), ['2027-03-28T00:59:00.000Z']);
      assert.deepEqual(momentsOf('2027-03-28', '01:00', UK), []);
      assert.deepEqual(momentsOf('2027-03-28', '01:59', UK), []);
      assert.deepEqual(asText(momentsOf('2027-03-28', '02:00', UK)), ['2027-03-28T01:00:00.000Z']);
      assert.deepEqual(asText(momentsOf('2027-03-27', '01:30', UK)), ['2027-03-27T01:30:00.000Z']);
      assert.deepEqual(asText(momentsOf('2027-03-29', '01:30', UK)), ['2027-03-29T00:30:00.000Z']);
    });

    it('31 October 2027: the clocks go back, 01:00 to 01:59 happen twice', () => {
      assert.deepEqual(asText(momentsOf('2027-10-31', '00:59', UK)), ['2027-10-30T23:59:00.000Z']);
      assert.deepEqual(asText(momentsOf('2027-10-31', '01:00', UK)), [
        '2027-10-31T00:00:00.000Z',
        '2027-10-31T01:00:00.000Z',
      ]);
      assert.deepEqual(asText(momentsOf('2027-10-31', '01:59', UK)), [
        '2027-10-31T00:59:00.000Z',
        '2027-10-31T01:59:00.000Z',
      ]);
      assert.deepEqual(asText(momentsOf('2027-10-31', '02:00', UK)), ['2027-10-31T02:00:00.000Z']);
      assert.deepEqual(asText(momentsOf('2027-10-30', '01:30', UK)), ['2027-10-30T00:30:00.000Z']);
      assert.deepEqual(asText(momentsOf('2027-11-01', '01:30', UK)), ['2027-11-01T01:30:00.000Z']);
    });

    it('every moment comes back as itself: all year, and finely around both changes', () => {
      const MINUTE = 60_000;
      const spans: [string, string, number][] = [
        ['2027-01-01T00:00:00Z', '2028-01-01T00:00:00Z', 7 * 60 * MINUTE],
        ['2027-03-26T00:00:00Z', '2027-03-31T00:00:00Z', 15 * MINUTE],
        ['2027-10-29T00:00:00Z', '2027-11-03T00:00:00Z', 15 * MINUTE],
      ];
      for (const [from, to, step] of spans) {
        for (let ms = utc(from); ms < utc(to); ms += step) {
          const found = momentsOf(dayIn(ms, UK), clockIn(ms, UK), UK);
          if (!found.includes(ms)) assert.fail(new Date(ms).toISOString());
        }
      }
    });

    it('goes one day back and forward, also around a clock change', () => {
      assert.equal(addDays('2026-12-31', 1), '2027-01-01');
      assert.equal(addDays('2028-02-28', 1), '2028-02-29');
      for (const day of ['2027-03-27', '2027-03-28', '2027-10-30', '2027-10-31']) {
        const next = addDays(day, 1);
        assert.equal(Number(next.slice(-2)), (Number(day.slice(-2)) % 31) + 1);
        assert.equal(addDays(next, -1), day);
      }
    });

    it('writes a day in words', () => {
      assert.equal(longDay('2026-12-30'), 'Wednesday 30 December 2026');
      assert.equal(shortDay('2026-12-30'), 'Wed 30 Dec 2026');
      assert.equal(longDay('2027-03-28'), 'Sunday 28 March 2027');
    });

    it('writes a time range, with both dates over midnight', () => {
      assert.equal(
        timeRange(utc('2026-12-30T09:00:00Z'), utc('2026-12-30T10:30:00Z'), UK),
        '09:00 to 10:30',
      );
      assert.equal(
        timeRange(utc('2026-12-30T23:00:00Z'), utc('2026-12-31T01:00:00Z'), UK),
        'Wed 30 Dec 2026 23:00 to Thu 31 Dec 2026 01:00',
      );
      // In summer 23:30 UTC is half past midnight in the UK: one day only.
      assert.equal(
        timeRange(utc('2027-07-14T23:30:00Z'), utc('2027-07-15T00:30:00Z'), UK),
        '00:30 to 01:30',
      );
    });

    it('adds the date to a time on another day', () => {
      const ms = utc('2026-12-31T08:15:00Z');
      assert.equal(clockBeside(ms, UK, '2026-12-31'), '08:15');
      assert.equal(clockBeside(ms, UK, '2026-12-30'), '08:15 on Thu 31 Dec 2026');
    });

    it('reads a time of the server', () => {
      assert.equal(readTime('2026-12-30T09:00:00+00:00'), utc('2026-12-30T09:00:00Z'));
      assert.equal(readTime('2026-12-30T09:00:00.123456+00:00'), utc('2026-12-30T09:00:00.123Z'));
      assert.equal(readTime('2027-07-15T10:00:00+01:00'), utc('2027-07-15T09:00:00Z'));
      assert.equal(readTime('2026-12-30T09:00:00Z'), utc('2026-12-30T09:00:00Z'));
    });
  });
}

describe('what is refused', () => {
  it('a time without an offset, or that is no time', () => {
    const wrong = ['2026-12-30T09:00:00', '2026-12-30', 'infinity', '', '2026-13-01T09:00:00Z', null, 0];
    for (const value of wrong) assert.equal(readTime(value), null, String(value));
  });

  it('a day that does not exist, before any call', () => {
    const wrong = [
      '2027-02-30',
      '2027-02-29',
      '2027-13-01',
      '2027-00-10',
      '2027-01-00',
      'abc',
      '',
      '30-12-2026',
      '2027-1-5',
      ' 2027-01-05',
      '2027-01-05\n',
      '2027-01-05T00:00',
      '1999-12-31',
      '2101-01-01',
      null,
      undefined,
      ['2027-01-05'],
    ];
    for (const value of wrong) assert.equal(isRealDay(value), false, String(value));
    for (const value of ['2000-01-01', '2028-02-29', '2100-12-31']) {
      assert.equal(isRealDay(value), true, value);
    }
  });

  it('a clock time that does not exist', () => {
    for (const value of ['24:00', '9:00', '09:60', '09:00:00', '', null]) {
      assert.equal(isRealClock(value), false, String(value));
    }
    assert.equal(isRealClock('00:00') && isRealClock('23:59'), true);
  });

  it('a time zone the browser does not know', () => {
    for (const value of ['Europe/Nowhere', '', null, undefined]) {
      assert.equal(isRealZone(value), false, String(value));
    }
    assert.equal(isRealZone(UK), true);
  });
});
