// Tests for src/lib/visits/location-reason.ts: the three extra facts sent with
// a check-in or check-out. Run with: npm test
// The codes are the server's: see backend/docs/visit-notes.md. Fake data only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  eventExtras,
  extrasMetadata,
  type FixWithMock,
  LOCATION_REASONS,
  readExtras,
  type SearchEnd,
  timeoutCause,
} from '../src/lib/visits/location-reason.ts';

const DEVICE = '0b5e6c1a-2f3d-4e5f-8a9b-0c1d2e3f4a5b';
const fix = (mocked?: boolean | null): FixWithMock => ({
  latitude: 51.5,
  longitude: -0.12,
  accuracy: 12,
  takenAt: 1_000,
  mocked,
});

describe('the time limit', () => {
  test('Android cannot deliver positions: no provider', () => {
    assert.equal(timeoutCause(false), 'no_provider');
  });

  test('it can, or the phone does not say: timed out', () => {
    assert.equal(timeoutCause(true), 'timed_out');
    assert.equal(timeoutCause(undefined), 'timed_out');
  });
});

describe('with a location', () => {
  test('no reason, whatever the search said', () => {
    for (const ended of ['found', 'timed_out', 'error'] as SearchEnd[]) {
      assert.equal(eventExtras(fix(false), ended).location_reason, null, ended);
    }
  });

  test('the faked flag: yes, no, or empty when the phone did not say', () => {
    assert.equal(eventExtras(fix(true), 'found').is_mock, true);
    assert.equal(eventExtras(fix(false), 'found').is_mock, false);
    assert.equal(eventExtras(fix(undefined), 'found').is_mock, null);
    assert.equal(eventExtras(fix(null), 'found').is_mock, null);
  });
});

describe('without a location', () => {
  test('each way a search ends has its code, and no faked flag', () => {
    const cases: [SearchEnd, string][] = [
      ['permission_denied', 'permission_denied'],
      ['location_off', 'location_off'],
      ['timed_out', 'timed_out'],
      ['no_provider', 'no_provider'],
      ['error', 'other'],
      ['app_closed', 'other'],
      ['found', 'other'],
    ];
    for (const [ended, reason] of cases) {
      assert.deepEqual(eventExtras(null, ended), { location_reason: reason, is_mock: null }, ended);
    }
  });

  test("the server's five codes", () => {
    assert.deepEqual(
      [...LOCATION_REASONS],
      ['permission_denied', 'location_off', 'timed_out', 'no_provider', 'other'],
    );
  });
});

describe('travelling with the check-in', () => {
  test('what is packed comes back the same', () => {
    for (const extras of [
      { location_reason: null, is_mock: true },
      { location_reason: 'timed_out', is_mock: null },
    ] as const) {
      assert.deepEqual(readExtras(extrasMetadata(DEVICE, extras)), { device_id: DEVICE, ...extras });
    }
    assert.deepEqual(readExtras(extrasMetadata(null, { location_reason: 'other', is_mock: null })), {
      device_id: null,
      location_reason: 'other',
      is_mock: null,
    });
  });

  test('only the three keys, never a position', () => {
    const packed = JSON.parse(extrasMetadata(DEVICE, { location_reason: null, is_mock: false }));
    assert.deepEqual(Object.keys(packed).sort(), ['device_id', 'is_mock', 'location_reason']);
  });

  test('empty or unreadable: three empties', () => {
    const empty = { device_id: null, location_reason: null, is_mock: null };
    for (const metadata of [null, undefined, '', 'not json', '[1,2]', 'null', '42']) {
      assert.deepEqual(readExtras(metadata), empty, String(metadata));
    }
  });

  test('odd values are dropped, good ones kept', () => {
    assert.deepEqual(
      readExtras(JSON.stringify({ device_id: 'phone-1', location_reason: 'timed_out', is_mock: true })),
      { device_id: null, location_reason: 'timed_out', is_mock: true },
    );
    assert.deepEqual(
      readExtras(JSON.stringify({ device_id: DEVICE, location_reason: 'gps_broken', is_mock: 'true' })),
      { device_id: DEVICE, location_reason: null, is_mock: null },
    );
  });
});
