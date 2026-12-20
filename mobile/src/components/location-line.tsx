// The line shown while the app may not use the location, with a button that
// helps the carer turn it on (Task 17; the owner's wish, 2026-12-19). Shows
// nothing when all is well. Saying no is always fine: care goes on.

import { useEffect, useState } from 'react';
import { AppState, Platform } from 'react-native';

import {
  askLocationPermission,
  getLocationAccess,
  helpTurnOnLocation,
  type LocationAccess,
} from '@/lib/visits/location';

import { Notice } from './ui';

// The phone's own question appears by itself at most once each time the app
// is started.
let askedInThisRun = false;

// What is wrong and what the button does. Each cause has its own words: "turn
// it on" is confusing when the phone's location is on but this app is not
// allowed to use it (found on the phone, 2026-12-19).
const WORDS: Record<Exclude<LocationAccess, 'on'>, { problem: string; button: string }> = {
  askable: { problem: 'This app is not allowed to use your location yet.', button: 'Allow location' },
  refused: { problem: 'This app is not allowed to use your location.', button: 'Open settings' },
  switched_off: { problem: 'Location is switched off on this phone.', button: 'Turn on' },
};

// ask: show the phone's question now, if it may be asked. Never opens the
// settings by itself: that happens only when the carer taps the button.
export function LocationLine({ ask = false }: { ask?: boolean }) {
  const [access, setAccess] = useState<LocationAccess | null>(null);

  useEffect(() => {
    let current = true;
    async function check() {
      let now = await getLocationAccess();
      if (ask && !askedInThisRun && now === 'askable') {
        askedInThisRun = true;
        now = await askLocationPermission();
      }
      if (current) setAccess(now);
    }
    check();
    const checkAgain = () => getLocationAccess().then((now) => current && setAccess(now));
    // The carer may come back from the phone's settings.
    const opened = AppState.addEventListener('change', (state) => {
      if (state === 'active') checkAgain();
    });
    // Or close the panel at the top of the phone, where location can be
    // switched off. Android does not count that as leaving the app, so it
    // needs its own signal (found on the phone, 2026-12-20).
    const panelClosed =
      Platform.OS === 'android' ? AppState.addEventListener('focus', checkAgain) : null;
    return () => {
      current = false;
      opened.remove();
      panelClosed?.remove();
    };
  }, [ask]);

  if (access === null || access === 'on') return null;
  return (
    <Notice
      text={`${WORDS[access].problem} Check-ins still work, but without your location.`}
      action={{ label: WORDS[access].button, onPress: () => helpTurnOnLocation().then(setAccess) }}
    />
  );
}
