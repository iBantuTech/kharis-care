// The link behind "Open in Maps" (Task 17): hands the client's position, or
// else their address, to the phone's own maps app. No map inside our app, no
// map key, and never the client's name.
//
// Pure. The screen opens the link and must swallow the error if that fails:
// the phone's error message repeats the whole link, so the address, and it
// must never reach a log or an error report.
// Tested in mobile/tests/maps.test.ts.

import { isRealPoint, readNumber } from './visit-rules.ts';

export type MapsTarget = {
  latitude: string | null;
  longitude: string | null;
  address_line1: string | null;
  address_line2: string | null;
  town: string | null;
  postcode: string | null;
};

// null when there is neither a position nor an address.
export function mapsLink(client: MapsTarget, platform: 'android' | 'ios'): string | null {
  const point = {
    latitude: readNumber(client.latitude),
    longitude: readNumber(client.longitude),
  };
  const query = isRealPoint(point)
    ? `${point.latitude},${point.longitude}`
    : [client.address_line1, client.address_line2, client.town, client.postcode]
        .map((part) => part?.trim())
        .filter(Boolean)
        .join(', ');
  if (!query) return null;
  // "geo:0,0?q=" is Android's form for "show this place with a pin".
  const start = platform === 'ios' ? 'maps:?q=' : 'geo:0,0?q=';
  return start + encodeURIComponent(query);
}
