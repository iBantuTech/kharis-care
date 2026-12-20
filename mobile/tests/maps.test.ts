// Tests for src/lib/visits/maps.ts. Run with: npm test
// Fake addresses only.

import assert from 'node:assert/strict';
import { test } from 'node:test';

import { mapsLink, type MapsTarget } from '../src/lib/visits/maps.ts';

const client: MapsTarget = {
  latitude: '51.500000',
  longitude: '-0.120000',
  address_line1: '2 Fake Street',
  address_line2: null,
  town: 'Faketown',
  postcode: 'ZZ1 1ZZ',
};
const noPosition = { ...client, latitude: null, longitude: null };

test('the position, when there is one', () => {
  assert.equal(mapsLink(client, 'android'), 'geo:0,0?q=51.5%2C-0.12');
  assert.equal(mapsLink(client, 'ios'), 'maps:?q=51.5%2C-0.12');
});

test('else the address, without empty parts', () => {
  assert.equal(
    mapsLink(noPosition, 'android'),
    'geo:0,0?q=2%20Fake%20Street%2C%20Faketown%2C%20ZZ1%201ZZ',
  );
});

test('half a position, or an impossible one, is no position', () => {
  assert.match(mapsLink({ ...client, longitude: null }, 'android') ?? '', /Fake/);
  assert.match(mapsLink({ ...client, latitude: '95' }, 'android') ?? '', /Fake/);
});

test('an address cannot add anything to the link', () => {
  const link = mapsLink({ ...noPosition, address_line1: 'Flat 1&2 #3?' }, 'android') ?? '';
  assert.match(link, /Flat%201%262%20%233%3F/);
});

test('neither: no link', () => {
  const nothing = { ...noPosition, address_line1: ' ', town: null, postcode: '' };
  assert.equal(mapsLink(nothing, 'android'), null);
});
