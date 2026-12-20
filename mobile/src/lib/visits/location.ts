// Asking the phone where it is (Task 17). The ONLY file that uses the
// location package, so a change in it is dealt with in one place.
//
// It uses the package's newer half, 'expo-location/next' (a beta): on an
// Android phone without Google services it falls back to Android's own
// location, which the older half cannot do. See mobile/docs/visit-screens.md.
//
// The rules:
// - Only while the app is open on the screen. NEVER in the background (the
//   owner's decision, 2026-12-19): no background permission is ever asked.
// - Never in the way of care: nothing here throws, and every answer comes
//   within the time limit. "No location" is a normal answer (null).
// - Never logged, never in an error report.

import {
  Location,
  LocationProfile,
  LocationProvider,
  type Position,
  type PositionWatchHandle,
} from 'expo-location/next';
import { Linking, Platform } from 'react-native';

import { LOCATION_WAIT_MS } from './constants.ts';
import { betterFix, type Fix, isGoodEnough, isUsableFix } from './visit-rules.ts';

// --- May we use the location? -----------------------------------------------------

// - 'on': ready.
// - 'askable': the phone can still show its permission question.
// - 'refused': only the app's page in the phone's settings can change it now.
// - 'switched_off': allowed, but location is off for the whole phone.
export type LocationAccess = 'on' | 'askable' | 'refused' | 'switched_off';

function readAccess(answer: { granted: boolean; canAskAgain: boolean }): LocationAccess {
  if (!answer.granted) return answer.canAskAgain ? 'askable' : 'refused';
  return Location.hasLocationServicesEnabled() ? 'on' : 'switched_off';
}

export async function getLocationAccess(): Promise<LocationAccess> {
  try {
    return readAccess(await Location.getForegroundPermissions());
  } catch {
    return 'refused';
  }
}

// Only the phone's own permission question, when it may still be asked. Never
// opens the settings or asks to switch location on: that is only for the
// button (CodeRabbit, 2026-12-20).
export async function askLocationPermission(): Promise<LocationAccess> {
  try {
    const access = await getLocationAccess();
    if (access !== 'askable') return access;
    return readAccess(await Location.requestForegroundPermissions());
  } catch {
    return getLocationAccess();
  }
}

// Helps the carer turn it on, one step at a time, and returns how it stands
// afterwards. Saying no is always fine: care goes on without a location.
export async function helpTurnOnLocation(): Promise<LocationAccess> {
  try {
    let access = await getLocationAccess();
    if (access === 'askable') {
      access = readAccess(await Location.requestForegroundPermissions());
    } else if (access === 'refused') {
      await Linking.openSettings();
    }
    if (access === 'switched_off') {
      // Android: a question on top of the app, or the phone's location page
      // when there are no Google services. iPhones have no such question.
      if (Platform.OS === 'android') await Location.enableLocationServices();
      else await Linking.openSettings();
      access = await getLocationAccess();
    }
    return access;
  } catch {
    return getLocationAccess();
  }
}

// --- Finding the location ------------------------------------------------------------

function toFix(position: Position): Fix {
  return {
    latitude: position.coordinates.latitude,
    longitude: position.coordinates.longitude,
    accuracy: position.horizontalAccuracy,
    takenAt: position.timestamp,
  };
}

// The best location for something that happened at `since` (milliseconds):
// looks until 20 seconds after it, and stops early at 20 metres or better.
// null: no permission, location switched off, or nothing usable in time.
//
// Never uses a location that arrives after the limit, even if the phone
// slept in between: a later place must never be put on an earlier tap.
export function findLocation(since: number): Promise<Fix | null> {
  const until = since + LOCATION_WAIT_MS;

  return new Promise((resolve) => {
    let best: Fix | null = null;
    let watcher: PositionWatchHandle | null = null;
    let finished = false;

    function finish() {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      try {
        watcher?.dispose();
      } catch {
        // Already stopped.
      }
      resolve(best);
    }

    function onPosition(position: Position) {
      if (finished) return;
      if (Date.now() > until) return finish();
      const fix = toFix(position);
      if (!isUsableFix(fix, since)) return;
      best = betterFix(best, fix);
      if (isGoodEnough(best)) finish();
    }

    const left = Math.min(Math.max(until - Date.now(), 0), LOCATION_WAIT_MS);
    const timer = setTimeout(finish, left);

    async function start() {
      const { granted } = await Location.getForegroundPermissions();
      if (finished) return;
      if (!granted || !Location.hasLocationServicesEnabled()) return finish();
      // FITNESS: the most exact setting meant for someone on foot. An error
      // from the phone is not the end: a location may still arrive in time.
      const started = Location.watchPosition({ profile: LocationProfile.FITNESS, onPosition });
      // A good location may already have arrived while it was starting.
      if (finished) started.dispose();
      else watcher = started;
    }

    start().catch(finish);
  });
}

// --- Development-only test helper -------------------------------------------------------
// Makes a phone WITH Google services use Android's own location, as a phone
// without them does. For the phone checklist. Lasts until the app closes. Has
// no effect in a production build.

export function devUseAndroidLocation(on: boolean): void {
  if (!__DEV__ || Platform.OS !== 'android') return;
  const android = LocationProvider.Android();
  Location.setLocationProvider(
    on ? android : LocationProvider.Fallback([LocationProvider.Gms(), android]),
  );
}

// "Fallback: GMS -> Android" normally, "Android" when the helper is on.
export function devLocationProviderName(): string {
  if (!__DEV__ || Platform.OS !== 'android') return '';
  return Location.getSelectedLocationProviderName();
}
