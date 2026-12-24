// Tests for src/lib/sentry-scrub.ts: what may leave the phone in an error
// report. Run with: npm test
// Every value here is made up.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { cleanBreadcrumb, cleanEvent, maskText } from '../src/lib/sentry-scrub.ts';

const USER = '11111111-2222-4333-8444-555555555555';
const AGENCY = '99999999-8888-4777-8666-555555555555';

// Values that must never be found anywhere in what is sent.
const SECRETS = [
  '51.501234',
  '-0.141234',
  'Test Client A1',
  '1940-01-01',
  '2 Fake Street',
  'ZZ1 1ZZ',
];

function assertClean(sent: unknown) {
  const text = JSON.stringify(sent);
  for (const secret of SECRETS) assert.ok(!text.includes(secret), `found: ${secret}`);
}

describe('masks for the visit screens', () => {
  const cases: [string, string, string][] = [
    ['a position', 'at 51.501234, -0.141234', 'at [position], [position]'],
    ['a named latitude', '{"latitude":51.5,"longitude":"-0.14"}', '{"latitude":[filtered],"longitude":"[filtered]"}'],
    ['an accuracy', 'accuracy_m=12.5', 'accuracy_m=[filtered]'],
    ['a maps link', 'Could not open geo:51.5,-0.1?q=2 Fake Street', 'Could not open [map link]'],
    ['an iPhone maps link', 'maps:?q=2%20Fake%20Street', '[map link]'],
    ['a date of birth', 'born 1940-01-01 here', 'born [date] here'],
    ['a time', 'at 2027-01-20T09:00:00Z', 'at [date]T09:00:00Z'],
    ['a postcode', 'go to ZZ1 1ZZ now', 'go to [postcode] now'],
  ];
  for (const [name, input, expected] of cases) {
    test(name, () => assert.equal(maskText(input), expected));
  }

  test('ids, versions and plain words are kept', () => {
    for (const text of [USER, AGENCY, 'version 58.0.24', 'took 12.5 ms', '/visit/[id]']) {
      assert.equal(maskText(text), text);
    }
  });
});

describe('the masks from before still work', () => {
  const cases: [string, string][] = [
    ['test.person@test.local', '[email]'],
    ['Bearer fakebearer123', 'Bearer [token]'],
    ['access_token=fake-value-1', 'access_token=[filtered]'],
    ['https://example.test/callback?code=1', 'https://example.test/callback'],
    ['NI QQ 12 34 56 C', 'NI [ni]'],
    ['Failing row contains (fake note text)', '[row]'],
  ];
  for (const [input, expected] of cases) {
    test(expected, () => assert.equal(maskText(input), expected));
  }
});

describe('a whole report', () => {
  const sent = cleanEvent({
    type: undefined,
    event_id: 'abc',
    message: 'failed at 51.501234, -0.141234 for 1940-01-01, ZZ1 1ZZ',
    exception: { values: [{ type: 'Error', value: 'latitude: 51.501234' }] },
    user: { id: USER, email: 'test.person@test.local', ip_address: '192.0.2.1' },
    tags: { agency_id: AGENCY, screen: '/visit/[id]', client: 'Test Client A1' },
    extra: { address: '2 Fake Street', latitude: 51.501234 },
    contexts: {
      visit: { client: 'Test Client A1' },
      device: { model: 'SM-G960U1', name: 'Test Client A1' },
    },
    request: { url: 'geo:51.501234,-0.141234' },
    breadcrumbs: [
      { category: 'console', message: 'Test Client A1, 2 Fake Street' },
      { category: 'fetch', data: { url: 'https://x.test/?lat=51.501234' } },
      {
        category: 'navigation',
        message: '/visit/[id]',
        data: { to: '/visit/[id]', params: 'Test Client A1' },
      },
    ],
  });

  test('carries no position, name, date of birth or address', () => assertClean(sent));

  test('still says who and where', () => {
    assert.deepEqual(sent.user, { id: USER });
    assert.deepEqual(sent.tags, { agency_id: AGENCY, screen: '/visit/[id]' });
    assert.deepEqual(sent.contexts, { device: { model: 'SM-G960U1' } });
    assert.equal(sent.extra, undefined);
    assert.equal(sent.request, undefined);
  });

  test('keeps only the screen change from the trail', () => {
    assert.equal(sent.breadcrumbs?.length, 1);
    assert.deepEqual(sent.breadcrumbs?.[0].data, { to: '/visit/[id]' });
    assert.equal(cleanBreadcrumb({ category: 'console', message: 'anything' }), null);
  });
});

describe('notes, task labels and drafts (Task 18c)', () => {
  const VISIT = '22222222-3333-4444-8555-666666666666';
  const WORDS = ['She said', 'then slept', 'Help with a shower', 'Fake draft words', 'Fake%20words'];

  test('quoted JSON keeps the ids and loses the words', () => {
    const masked = maskText(
      `{"p_body":"She said \\"no\\" then\\nslept","p_visit_id":"${VISIT}"}`,
    );
    assert.equal(masked, `{"p_body":[filtered],"p_visit_id":"${VISIT}"}`);
    for (const key of ['note', 'label', 'draft', 'body']) {
      assert.equal(maskText(`{"${key}":"Fake words, here"}`), `{"${key}":[filtered]}`, key);
    }
  });

  test('single quotes', () => {
    assert.equal(maskText("'label': 'Help with a shower'"), "'label': [filtered]");
  });

  test('a door argument without quotes: to the end of the line', () => {
    assert.equal(
      maskText('p_note: fake words to the end\nnext line kept'),
      'p_note: [filtered]\nnext line kept',
    );
    assert.equal(maskText('p_label=Help with a shower'), 'p_label=[filtered]');
  });

  test('link style', () => {
    assert.equal(maskText('body=Fake%20words&x=1'), 'body=[filtered]&x=1');
  });

  test('our own issue titles stay readable', () => {
    for (const title of [
      'Rejected visit note: not_sent',
      'Rejected task answer: invalid_record',
      'Rejected note: invalid_record',
    ]) {
      assert.equal(maskText(title), title);
    }
  });

  test('a whole report carries none of the words', () => {
    const sent = cleanEvent({
      type: undefined,
      event_id: 'def',
      message: `upload failed {"p_body":"She said no then slept","p_visit_id":"${VISIT}"}`,
      exception: { values: [{ type: 'Error', value: "'label': 'Help with a shower'" }] },
      user: { id: USER },
      tags: { agency_id: AGENCY, screen: '/visit/[id]', note: 'Fake draft words' },
      extra: { draft: 'Fake draft words', body: 'She said no then slept' },
      breadcrumbs: [
        { category: 'ui.input', message: 'Fake draft words' },
        { category: 'touch', message: 'Help with a shower' },
        {
          category: 'navigation',
          message: '/visit/[id]',
          data: { to: '/visit/[id]', action: 'body=Fake%20words' },
        },
      ],
    });
    const text = JSON.stringify(sent);
    for (const words of WORDS) assert.ok(!text.includes(words), `found: ${words}`);
    assert.ok(text.includes(VISIT));
    assert.deepEqual(sent.tags, { agency_id: AGENCY, screen: '/visit/[id]' });
    assert.equal(sent.breadcrumbs?.length, 1);
  });
});
