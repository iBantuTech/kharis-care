// Tests for src/lib/session-rules.ts: who is signed in when the app opens,
// and what a failed renewal means (Task 14b). Run with: npm test
// The last group uses the real Supabase library with a fake network and a
// fake store: it fails if an upgrade changes what the app relies on.
// Fake data only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { createClient } from '@supabase/supabase-js';

import {
  decideStart,
  isSupabaseHealthy,
  nextCheckWait,
  readStoredSession,
  renewalIsStuck,
  sortRenewalAnswer,
  type StoredSession,
} from '../src/lib/session-rules.ts';

const NOW = Date.parse('2026-12-26T10:00:00Z');
const REFUSALS = [
  'refresh_token_not_found',
  'refresh_token_already_used',
  'session_not_found',
  'session_expired',
  'user_not_found',
  'user_banned',
];

// What the library stores and what the server sends (the fields we use).
const session = (changes: object = {}) => ({
  access_token: 'fake-access',
  refresh_token: 'fake-refresh',
  token_type: 'bearer',
  expires_in: 3600,
  expires_at: NOW / 1000 + 3600,
  user: { id: 'user-a' },
  ...changes,
});

describe('reading the stored session', () => {
  const read = (changes: object) => readStoredSession(JSON.stringify(session(changes)));

  test('nothing stored', () => {
    assert.deepEqual(readStoredSession(null), { kind: 'none' });
  });

  test('a session: the user and the end time only, never a token', () => {
    assert.deepEqual(read({}), { kind: 'found', userId: 'user-a', expiresAt: NOW + 3_600_000 });
  });

  test('damaged text is unreadable, not "signed out"', () => {
    for (const raw of ['', 'null', '{}', '[]', '5', '{"access_token":"fake', 'not json']) {
      assert.deepEqual(readStoredSession(raw), { kind: 'unreadable' }, raw);
    }
  });

  test('a missing or wrong field is unreadable', () => {
    for (const changes of [
      { access_token: undefined },
      { refresh_token: '' },
      { expires_at: undefined },
      { expires_at: '1000' },
      { user: undefined },
      { user: null },
      { user: { id: 5 } },
    ]) {
      assert.deepEqual(read(changes), { kind: 'unreadable' }, JSON.stringify(changes));
    }
  });
});

describe('what the app does when it opens', () => {
  const found = (msLeft: number): StoredSession => ({
    kind: 'found',
    userId: 'user-a',
    expiresAt: NOW + msLeft,
  });

  test('no stored session: sign in, whatever else is on the phone', () => {
    for (const identity of [null, 'user-a', 'unreadable'] as const) {
      assert.equal(decideStart({ kind: 'none' }, identity, NOW), 'sign_in');
    }
  });

  test('unreadable session or identity: sign in, and clear nothing', () => {
    for (const identity of [null, 'user-a', 'unreadable'] as const) {
      assert.equal(decideStart({ kind: 'unreadable' }, identity, NOW), 'sign_in_unreadable');
    }
    assert.equal(decideStart(found(3_600_000), 'unreadable', NOW), 'sign_in_unreadable');
  });

  // The same whether the token is valid, or ran out three days ago.
  for (const [name, msLeft] of [
    ['valid', 3_600_000],
    ['expired', -72 * 3_600_000],
  ] as const) {
    test(`${name} token, no identity on this phone: finish online`, () => {
      assert.equal(decideStart(found(msLeft), null, NOW), 'finish_online');
    });

    test(`${name} token, another user's identity: open nobody's data`, () => {
      assert.equal(decideStart(found(msLeft), 'user-b', NOW), 'other_user');
    });
  }

  test('valid: check, then open. Expired, however long ago: open now', () => {
    assert.equal(decideStart(found(3_600_000), 'user-a', NOW), 'check_then_open');
    assert.equal(decideStart(found(-1), 'user-a', NOW), 'open_now');
    assert.equal(decideStart(found(-72 * 3_600_000), 'user-a', NOW), 'open_now');
  });

  test('the 90 seconds before the end count as expired', () => {
    assert.equal(decideStart(found(89_999), 'user-a', NOW), 'open_now');
    assert.equal(decideStart(found(90_000), 'user-a', NOW), 'check_then_open');
    assert.equal(decideStart(found(90_001), 'user-a', NOW), 'check_then_open');
  });
});

describe('the answer to a renewal', () => {
  test('a complete session: renewed', () => {
    assert.deepEqual(sortRenewalAnswer(200, session()), { kind: 'renewed' });
  });

  test('an incomplete session: later', () => {
    for (const changes of [
      { access_token: undefined },
      { refresh_token: undefined },
      { expires_in: 0 },
      { user: undefined },
    ]) {
      assert.deepEqual(sortRenewalAnswer(200, session(changes)), { kind: 'later', code: null });
    }
  });

  test('each refusal code, in both error shapes: refused', () => {
    for (const code of REFUSALS) {
      const refused = { kind: 'refused', code };
      assert.deepEqual(sortRenewalAnswer(400, { code, message: 'x' }), refused);
      assert.deepEqual(sortRenewalAnswer(400, { code: 400, error_code: code, msg: 'x' }), refused);
      assert.deepEqual(sortRenewalAnswer(403, { code }), refused);
    }
  });

  test('a refusal code with status 200 or 500: later', () => {
    for (const status of [200, 500]) {
      for (const code of REFUSALS) {
        assert.deepEqual(sortRenewalAnswer(status, { code }), { kind: 'later', code });
        assert.deepEqual(sortRenewalAnswer(status, { code: status, error_code: code }), {
          kind: 'later',
          code,
        });
      }
    }
  });

  test('every other error, known or not: later', () => {
    for (const [status, code] of [
      [429, 'over_request_rate_limit'],
      [408, 'request_timeout'],
      [401, 'bad_jwt'],
      [400, 'validation_failed'],
      [500, 'unexpected_failure'],
      [400, 'a_code_made_up_next_year'],
    ] as const) {
      assert.deepEqual(sortRenewalAnswer(status, { code }), { kind: 'later', code });
      assert.deepEqual(sortRenewalAnswer(status, { code: status, error_code: code }), {
        kind: 'later',
        code,
      });
    }
  });

  test('a Wi-Fi page, or JSON that is not ours: later, without a code', () => {
    for (const status of [200, 403, 511]) {
      assert.deepEqual(sortRenewalAnswer(status, undefined), { kind: 'later', code: null });
    }
    for (const body of [null, 'text', 5, [], {}, { message: 'Invalid API key' }]) {
      assert.deepEqual(sortRenewalAnswer(401, body), { kind: 'later', code: null });
    }
  });

  test('server text never gets out as a code', () => {
    for (const code of ['Token abc123 is wrong', 'user@test.local', 'a'.repeat(51), '']) {
      assert.deepEqual(sortRenewalAnswer(400, { code }), { kind: 'later', code: null });
    }
  });
});

describe('is the server back?', () => {
  const health = { version: 'v2.0.0', name: 'GoTrue', description: 'x' };

  test("only Supabase's own answer counts", () => {
    assert.equal(isSupabaseHealthy(200, health), true);
    assert.equal(isSupabaseHealthy(500, health), false);
    assert.equal(isSupabaseHealthy(200, { ...health, name: 'Hotel Wi-Fi' }), false);
    assert.equal(isSupabaseHealthy(200, { name: 'GoTrue' }), false);
  });

  test('a Wi-Fi page does not count', () => {
    for (const status of [200, 403, 511]) assert.equal(isSupabaseHealthy(status, undefined), false);
  });

  test('it asks after 2, 4 and 8 seconds, then every 15', () => {
    assert.deepEqual([0, 1, 2, 3, 100].map(nextCheckWait), [2_000, 4_000, 8_000, 15_000, 15_000]);
  });

  test('two failed renewals in a row before the carer is told', () => {
    assert.deepEqual([0, 1, 2, 3].map(renewalIsStuck), [false, false, true, true]);
  });
});

describe('the real Supabase library', () => {
  // The name today's phones already use. If the library's own name changes,
  // every carer would be signed out by the upgrade.
  const KEY = 'sb-project-auth-token';

  function client(store: Map<string, string>, answer: () => Response) {
    return createClient('https://project.supabase.test', 'sb_publishable_fake', {
      auth: {
        storage: {
          getItem: async (key: string) => store.get(key) ?? null,
          setItem: async (key: string, value: string) => void store.set(key, value),
          removeItem: async (key: string) => void store.delete(key),
        },
        detectSessionInUrl: false,
      },
      global: { fetch: async () => answer() },
    });
  }

  const reply = (status: number, body: object) =>
    new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

  test('what it stores at sign-in can be read, under the name we expect', async () => {
    const store = new Map<string, string>();
    const supabase = client(store, () => reply(200, session()));
    const { error } = await supabase.auth.signInWithPassword({
      email: 'carer@test.local',
      password: 'fake',
    });
    await supabase.auth.stopAutoRefresh();
    assert.equal(error, null);
    assert.deepEqual(readStoredSession(store.get(KEY) ?? null), {
      kind: 'found',
      userId: 'user-a',
      expiresAt: NOW + 3_600_000,
    });
  });

  test('no network with an expired token: it says "nobody", but keeps the session', async (t) => {
    // The library tries for 25 seconds: the clock is run by hand.
    t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'], now: NOW });
    const raw = JSON.stringify(session({ expires_at: NOW / 1000 - 10 }));
    const store = new Map([[KEY, raw]]);
    t.mock.method(console, 'warn', () => {});
    const supabase = client(store, () => {
      throw new TypeError('Network request failed');
    });
    let first: string | null = null;
    supabase.auth.onAuthStateChange((event, current) => {
      first ??= `${event} ${current === null ? 'nobody' : 'somebody'}`;
    });
    for (let second = 0; second < 40 && first === null; second++) {
      await new Promise((resolve) => setImmediate(resolve));
      t.mock.timers.tick(1_000);
    }
    await supabase.auth.stopAutoRefresh();
    assert.equal(first, 'INITIAL_SESSION nobody');
    assert.equal(store.get(KEY), raw);
  });

  test('a clear refusal, in both error shapes: it removes the session', async (t) => {
    t.mock.method(console, 'warn', () => {});
    for (const body of [
      { code: 'refresh_token_not_found', message: 'x' },
      { code: 400, error_code: 'refresh_token_not_found', msg: 'x' },
    ]) {
      const store = new Map([[KEY, JSON.stringify(session({ expires_at: 1 }))]]);
      const supabase = client(store, () => reply(400, body));
      const { data } = await supabase.auth.getSession();
      await supabase.auth.stopAutoRefresh();
      assert.equal(data.session, null);
      assert.equal(store.has(KEY), false);
    }
  });
});
