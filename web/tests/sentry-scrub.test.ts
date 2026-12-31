// What may leave the web app in a Sentry report (Tasks 12 and 19b,
// lib/sentry-scrub.ts). Fake values only.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import type { ErrorEvent } from '@sentry/nextjs';

import { cleanAddress, cleanBreadcrumb, cleanEvent, MAX_TEXT, maskText } from '../lib/sentry-scrub.ts';

// The phone's real file, read only. Loaded by address, so that the type check
// does not need the phone's packages.
const phoneFile = new URL('../../mobile/src/lib/sentry-scrub.ts', import.meta.url).href;
const phone: { maskText: (value: unknown) => string | undefined } = await import(phoneFile);

const ID = '3f2a9c1e-5b6d-4e7f-8a9b-0c1d2e3f4a5b';
const JWT = 'eyJhbGciOiJub25lIn0.eyJzdWIiOiJmYWtlIn0.ZmFrZQ';

// [name, a text with a fake value, the value that must be gone, what is left]
const MASKED: [string, string, string, string][] = [
  ['web address', 'at https://example.test/a?token=fake1#x', 'fake1', 'at https://example.test/a'],
  ['body, quoted', '{"body":"fake \\"words\\" here","n":1}', 'words', '{"body":[filtered],"n":1}'],
  ['note, quoted', "{'note': 'fake words'}", 'words', "{'note': [filtered]}"],
  ['label, quoted', '{"label":"Fake task"}', 'Fake', '{"label":[filtered]}'],
  ['draft, quoted', '{"draft": "fake draft"}', 'fake', '{"draft": [filtered]}'],
  ['p_body', 'p_body: fake words to the end', 'words', 'p_body: [filtered]'],
  ['p_note', 'p_note = fake words', 'words', 'p_note = [filtered]'],
  ['p_label', 'p_label=Fake task', 'Fake', 'p_label=[filtered]'],
  ['body=', 'x body=fake&y=1', 'fake', 'x body=[filtered]&y=1'],
  ['row', 'Failing row contains (Test Client B3, 1940-02-28)', 'Client', '[row]'],
  ['key', 'Key (display_name)=(Test Client B3) exists', 'Client', '[key]'],
  ['bearer', 'Bearer fakebearer123', 'fakebearer', 'Bearer [token]'],
  ['jwt', `got ${JWT}`, 'eyJ', 'got [token]'],
  ['password', 'password=fakepass', 'fakepass', 'password=[filtered]'],
  ['email', 'mail test.person@test.local', 'test.person', 'mail [email]'],
  ['ni', 'ni QQ 12 34 56 C', '34', 'ni [ni]'],
  ['map link', 'open geo:51.5,-0.12?q=2 Fake Street', 'Fake', 'open [map link]'],
  ['latitude', '"latitude":51.5', '51.5', '"latitude":[filtered]'],
  ['longitude', 'longitude = -0.12', '0.12', 'longitude = [filtered]'],
  ['accuracy', 'accuracy_m: 12.5', '12.5', 'accuracy_m: [filtered]'],
  ['position', 'near -0.1234', '0.1234', 'near [position]'],
  ['date', 'born 1940-02-28', '1940', 'born [date]'],
  ['date and time', 'at 1940-02-28T09:00:00Z', '1940', 'at [date]T09:00:00Z'],
  ['postcode', 'in ZZ3 3ZZ', '3ZZ', 'in [postcode]'],
  ['long key', `key ${'a1'.repeat(20)}`, 'a1a1', 'key [token]'],
];

const KEPT = [
  'Rejected visit note: not_sent',
  'Manager call failed: list_visits, P0001',
  `agency ${ID}`,
  'took 1.234 seconds',
  'Something went wrong.',
];

describe('the masks', () => {
  for (const [name, text, secret, expected] of MASKED) {
    it(name, () => {
      assert.ok(text.includes(secret));
      assert.equal(maskText(text), expected);
      assert.equal(maskText(text)?.includes(secret), false);
    });
  }

  it('leave ordinary texts and our own ids alone', () => {
    for (const text of KEPT) assert.equal(maskText(text), text);
  });

  it('give the same result as the phone\'s, for every text here', () => {
    for (const text of [...MASKED.map((row) => row[1]), ...KEPT, 'x'.repeat(MAX_TEXT + 1), 5]) {
      assert.equal(maskText(text), phone.maskText(text));
    }
  });
});

describe('page addresses', () => {
  it('lose the visit id, the query part and the fragment', () => {
    assert.equal(cleanAddress(`/visit/${ID}`), '/visit/[id]');
    assert.equal(cleanAddress(`/visit/${ID.toUpperCase()}?a=1#b`), '/visit/[id]');
    assert.equal(cleanAddress(`http://localhost:3000/visit/${ID}`), 'http://localhost:3000/visit/[id]');
    assert.equal(cleanAddress('/?day=2026-12-30'), '/');
    assert.equal(cleanAddress(undefined), undefined);
  });

  it('are clean everywhere in a report', () => {
    const event = {
      type: undefined,
      transaction: `GET /visit/${ID}`,
      request: { url: `http://localhost:3000/visit/${ID}?a=1`, method: 'GET', headers: { cookie: 'x' } },
      tags: { screen: `/visit/${ID}`, agency_id: ID, client: 'Test Client B3' },
      user: { id: ID, email: 'test.person@test.local' },
      extra: { answer: 'Test Client B3' },
      breadcrumbs: [
        { category: 'navigation', data: { from: `/visit/${ID}`, to: '/?day=2026-12-30' } },
        { category: 'fetch', data: { url: 'http://localhost:54321/rest/v1/rpc/read_visit' } },
        { category: 'console', message: 'Test Client B3' },
      ],
    } as unknown as ErrorEvent;
    const clean = cleanEvent(event);
    assert.equal(clean.transaction, 'GET /visit/[id]');
    assert.deepEqual(clean.request, { url: 'http://localhost:3000/visit/[id]', method: 'GET' });
    assert.deepEqual(clean.tags, { screen: '/visit/[id]', agency_id: ID });
    assert.deepEqual(clean.user, { id: ID });
    assert.equal(clean.breadcrumbs?.length, 1);
    assert.deepEqual(clean.breadcrumbs?.[0].data, { from: '/visit/[id]', to: '/' });
    const sent = JSON.stringify(clean);
    for (const secret of ['Test Client', 'test.local', 'cookie', 'rpc']) {
      assert.equal(sent.includes(secret), false, secret);
    }
  });

  it('are clean in the file names of an error, and script names stay readable', () => {
    const page = 'http://localhost:3000/visit/00000000-0000-4000-8000-000000000001';
    const script = 'http://localhost:3000/_next/static/chunks/0123456789abcdef0123456789abcdef01.js';
    const report = cleanEvent({
      type: undefined,
      exception: {
        values: [
          {
            type: 'Error',
            value: 'x',
            stacktrace: {
              frames: [
                { filename: page, abs_path: `${page}?a=1` },
                { filename: script, abs_path: script },
              ],
            },
          },
        ],
      },
    });
    const frames = report.exception?.values?.[0].stacktrace?.frames ?? [];
    assert.deepEqual(
      frames.map(({ filename, abs_path }) => [filename, abs_path]),
      [
        ['http://localhost:3000/visit/[id]', 'http://localhost:3000/visit/[id]'],
        [script, script],
      ],
    );
  });

  it('drops every breadcrumb but page changes', () => {
    for (const category of ['console', 'fetch', 'xhr', 'ui.click', 'ui.input', undefined]) {
      assert.equal(cleanBreadcrumb({ category, message: 'x' }), null);
    }
  });
});
