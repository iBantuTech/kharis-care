// The three extra facts sent with every check-in and check-out (Task 18c):
// which phone (an install id), why there is no location, and whether the phone
// said the location was faked (a mock location app). See
// backend/docs/visit-notes.md, "The event door: three new values".
//
// They are for managers only. They never stop anything: a missing or broken
// extra is simply sent empty. They travel with the check-in as PowerSync
// upload metadata, so the phone's visit_events table keeps its 12 columns.
// Ids and codes only, never a position.
//
// Pure: no database, no network, no location package. Tested in
// mobile/tests/location-reason.test.ts.

import type { Fix } from './visit-rules.ts';

// --- How a location search ended -----------------------------------------------

// Reported by location.ts (or record-event.ts for a tap finished at the next
// start of the app).
export type SearchEnd =
  | 'found' // A usable location.
  | 'permission_denied' // The app may not use the location.
  | 'location_off' // Location is switched off for the whole phone.
  | 'timed_out' // Nothing usable within the 20 seconds.
  | 'no_provider' // Android said it could not send positions at all.
  | 'error' // The location package failed.
  | 'app_closed'; // The app was closed during the wait.

// At the time limit: did Android say it could not deliver positions at all
// (no location source works)? iPhones never say: undefined.
export function timeoutCause(canDeliver: boolean | undefined): 'timed_out' | 'no_provider' {
  return canDeliver === false ? 'no_provider' : 'timed_out';
}

// --- The two location extras -----------------------------------------------------

// The server's codes for "why there is no location".
export const LOCATION_REASONS = [
  'permission_denied',
  'location_off',
  'timed_out',
  'no_provider',
  'other',
] as const;

export type LocationReason = (typeof LOCATION_REASONS)[number];

export type LocationExtras = {
  // Empty when there is a location.
  location_reason: LocationReason | null;
  // Empty when there is no location, or the phone did not say.
  is_mock: boolean | null;
};

// A location may carry the phone's "faked" flag.
export type FixWithMock = Fix & { mocked?: boolean | null };

export function eventExtras(fix: FixWithMock | null, ended: SearchEnd): LocationExtras {
  if (fix) {
    return { location_reason: null, is_mock: typeof fix.mocked === 'boolean' ? fix.mocked : null };
  }
  switch (ended) {
    case 'permission_denied':
    case 'location_off':
    case 'timed_out':
    case 'no_provider':
      return { location_reason: ended, is_mock: null };
    default:
      // 'error', 'app_closed', and 'found' without a location (cannot happen).
      return { location_reason: 'other', is_mock: null };
  }
}

// --- Travelling with the check-in --------------------------------------------------

export type EventExtras = LocationExtras & {
  // The install id: made once on this phone; NOT a hardware or advertising id.
  device_id: string | null;
};

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Packs the three for PowerSync's upload queue.
export function extrasMetadata(deviceId: string | null, extras: LocationExtras): string {
  const packed: EventExtras = {
    device_id: deviceId,
    location_reason: extras.location_reason,
    is_mock: extras.is_mock,
  };
  return JSON.stringify(packed);
}

// Unpacks them in the connector. Anything odd becomes empty, so a broken extra
// never stops the check-in being sent.
export function readExtras(metadata: string | null | undefined): EventExtras {
  const empty: EventExtras = { device_id: null, location_reason: null, is_mock: null };
  if (!metadata) return empty;
  let parsed: unknown;
  try {
    parsed = JSON.parse(metadata);
  } catch {
    return empty;
  }
  if (typeof parsed !== 'object' || parsed === null) return empty;
  const value = parsed as Record<string, unknown>;
  return {
    device_id:
      typeof value.device_id === 'string' && UUID.test(value.device_id) ? value.device_id : null,
    location_reason:
      typeof value.location_reason === 'string' &&
      (LOCATION_REASONS as readonly string[]).includes(value.location_reason)
        ? (value.location_reason as LocationReason)
        : null,
    is_mock: typeof value.is_mock === 'boolean' ? value.is_mock : null,
  };
}
