// Tests for src/lib/connection-keeper.ts (Task 14b): is the server back, and
// is the sign-in renewed? Run with: npm test
// The clock is run by hand. The last group uses the real Supabase library with
// the real renewal filter and session store. Fake data only.

import assert from 'node:assert/strict';
import { describe, test, type TestContext } from 'node:test';

import { createClient } from '@supabase/supabase-js';

import {
  askHealth,
  type ConnectionState,
  createConnectionKeeper,
  type RenewalFailure,
} from '../src/lib/connection-keeper.ts';
import { createRenewalFilter, type RenewalResult } from '../src/lib/renewal-filter.ts';
import type { StoredSession } from '../src/lib/session-rules.ts';
import { createSessionStore } from '../src/lib/session-store.ts';

const NOW = Date.parse('2026-12-26T10:00:00Z');
const HOUR = 3_600_000;
const TOO_MANY: RenewalResult = { kind: 'unclear', code: 'over_request_rate_limit', status: 429 };

async function settle(): Promise<void> {
  for (let i = 0; i < 6; i++) await new Promise((resolve) => setImmediate(resolve));
}

// A keeper with a pretend phone. `valid`: does the stored token still work?
function phone(t: TestContext, { valid = false, healthy = true } = {}) {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'], now: NOW });
  const calls: string[] = [];
  const states: ConnectionState[] = [];
  const reports: RenewalFailure[] = [];
  const checkTimes: number[] = [];
  let clock = 0;
  let asking = 0;
  const p = {
    calls,
    states,
    reports,
    checkTimes,
    mostAtOnce: 0,
    serverThere: false,
    signals: [] as AbortSignal[],
    stored: { kind: 'found', userId: 'user-a', expiresAt: valid ? NOW + HOUR : NOW - HOUR } as StoredSession,
    health: (async () => healthy) as () => Promise<boolean>,
    // One round of the library. By default it renews.
    renew: (async () => {
      keeper.renewalResult({ kind: 'renewed' });
      p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() + HOUR };
    }) as () => Promise<void>,
    count: (name: string) => calls.filter((call) => call === name).length,
    // Seconds of the hand-run clock, in steps of 0.1.
    async run(seconds: number) {
      await settle();
      for (let i = 0; i < Math.round(seconds * 10); i++) {
        clock += 0.1;
        t.mock.timers.tick(100);
        await settle();
      }
    },
  };
  const keeper = createConnectionKeeper({
    checkHealth: async (signal) => {
      calls.push('health');
      p.signals.push(signal);
      checkTimes.push(Math.round(clock * 10) / 10);
      p.mostAtOnce = Math.max(p.mostAtOnce, ++asking);
      const done = () => void asking--;
      signal.addEventListener('abort', done, { once: true });
      try {
        return await p.health();
      } finally {
        if (!signal.aborted) done();
        signal.removeEventListener('abort', done);
      }
    },
    readStoredSession: async () => p.stored,
    askForSession: async () => {
      calls.push('ask');
      await p.renew();
    },
    setServerThere: (there) => void (p.serverThere = there),
    startAutoRenewal: () => calls.push('auto on'),
    stopAutoRenewal: () => calls.push('auto off'),
    reconnectSync: () => calls.push('reconnect'),
    onBack: () => calls.push('back'),
    onRefused: (code) => calls.push(`refused ${code}`),
    reportNotRenewed: (failure) => reports.push(failure),
  });
  keeper.watch((state) => states.push(state));
  return { p, keeper };
}
const connected = { connected: true, connecting: false };
const dropped = { connected: false, connecting: false };
const connecting = { connected: false, connecting: true };
const never = () => new Promise<never>(() => {});

function open(keeper: ReturnType<typeof phone>['keeper']): void {
  keeper.setOnScreen(true);
  keeper.start();
}

describe('1. no renewal while offline', () => {
  test('expired and Supabase silent: the library is never asked, nobody else may ask', async (t) => {
    const { p, keeper } = phone(t, { healthy: false });
    open(keeper);
    await p.run(300);
    assert.equal(p.count('ask'), 0);
    assert.equal(p.count('auto on'), 0);
    assert.equal(p.serverThere, false);
    assert.equal(await keeper.mayAskForSession(), false);
    p.health = async () => true;
    await p.run(15);
    assert.equal(p.count('ask'), 1);
    assert.equal(await keeper.mayAskForSession(), true);
  });

  test('a valid token, or nothing to renew: always allowed', async (t) => {
    const { p, keeper } = phone(t, { valid: true, healthy: false });
    open(keeper);
    await p.run(30);
    assert.equal(await keeper.mayAskForSession(), true);
    for (const kind of ['none', 'unreadable'] as const) {
      p.stored = { kind };
      assert.equal(await keeper.mayAskForSession(), true);
    }
  });

  test('expired: not before the first answer, not after a sync drop, not in the background', async (t) => {
    const { p, keeper } = phone(t);
    p.health = never;
    open(keeper);
    await p.run(1);
    assert.equal(await keeper.mayAskForSession(), false);
    keeper.syncChanged(connected);
    p.renew = never;
    await p.run(1);
    assert.equal(await keeper.mayAskForSession(), true);
    keeper.syncChanged(dropped);
    assert.equal(await keeper.mayAskForSession(), false);
    keeper.syncChanged(connected);
    keeper.setOnScreen(false);
    assert.equal(await keeper.mayAskForSession(), false);
  });

  test('automatic renewal stops when sync drops or a health check fails', async (t) => {
    const { p, keeper } = phone(t, { valid: true, healthy: false });
    open(keeper);
    keeper.syncChanged(connected);
    await p.run(1);
    assert.deepEqual(p.calls, ['auto on', 'back']);
    keeper.syncChanged(dropped);
    assert.equal(p.calls.at(-1), 'auto off');
    await p.run(60);
    assert.equal(p.count('auto on'), 1);
  });
});

describe('2. automatic renewal starts when sync connects', () => {
  test('a normal start: no health question needed', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    open(keeper);
    await p.run(1);
    keeper.syncChanged(connected);
    await p.run(600);
    assert.deepEqual(p.calls, ['auto on', 'back']);
  });

  test('sync was connected before the keeper started (a fresh sign-in)', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    keeper.syncChanged(connected);
    open(keeper);
    await p.run(600);
    assert.deepEqual(p.calls, ['auto on', 'back']);
  });

  test('sync connects while a health question is still open', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    p.health = never;
    open(keeper);
    await p.run(3);
    assert.equal(p.count('health'), 1);
    keeper.syncChanged(connected);
    await p.run(1);
    assert.equal(p.count('auto on'), 1);
    assert.equal(p.signals[0].aborted, true);
  });
});

describe('3. "we are back"', () => {
  test('once per outage, although Supabase is asked again and again', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    open(keeper);
    await p.run(120);
    assert.ok(p.count('health') > 5);
    assert.equal(p.count('back'), 1);
    assert.equal(p.count('reconnect'), 1);
    p.health = async () => false;
    await p.run(20);
    p.health = async () => true;
    await p.run(60);
    assert.equal(p.count('back'), 2);
    assert.equal(p.count('reconnect'), 2);
  });

  test('sync connecting by itself: no reconnect; if it gives up, one', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    open(keeper);
    keeper.syncChanged(connecting);
    await p.run(20);
    assert.equal(p.count('back'), 1);
    assert.equal(p.count('reconnect'), 0);
    keeper.syncChanged(dropped);
    await p.run(60);
    assert.equal(p.count('reconnect'), 1);
    assert.equal(p.count('back'), 1);
  });

  test('not while the sign-in is not renewed', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => keeper.renewalResult(TOO_MANY);
    open(keeper);
    await p.run(60);
    assert.equal(p.count('back'), 0);
    assert.equal(p.count('reconnect'), 0);
  });

  test('stopped for a sign-out, then started again because it was blocked', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    open(keeper);
    keeper.syncChanged(connected);
    await p.run(1);
    keeper.stop();
    assert.equal(p.calls.at(-1), 'auto off');
    const before = p.calls.length;
    await p.run(120);
    assert.equal(p.calls.length, before);
    keeper.start();
    await p.run(1);
    assert.equal(p.count('auto on'), 2);
  });
});

describe('4. counting failed rounds', () => {
  test('eight failures in one round are one; two rounds bring the message', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => {
      if (p.count('ask') > 2) return; // The library's own wait: nothing sent.
      for (let i = 0; i < 8; i++) keeper.renewalResult({ kind: 'no_answer' });
    };
    open(keeper);
    await p.run(1);
    assert.equal(keeper.state(), 'ok');
    await p.run(1.5); // The second round has failed too, but nothing after it.
    assert.equal(p.count('ask'), 2);
    assert.equal(keeper.state(), 'ok');
    await p.run(4); // A good health answer after it.
    assert.equal(keeper.state(), 'not_renewed');
  });

  test('a failure with no good health answer after it does not count', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => {
      keeper.renewalResult({ kind: 'no_answer' });
      p.health = async () => false; // The signal is gone again.
    };
    open(keeper);
    for (let i = 0; i < 6; i++) {
      await p.run(20);
      assert.equal(keeper.state(), 'no_connection');
      p.health = async () => true;
      await p.run(15);
      assert.notEqual(keeper.state(), 'not_renewed');
    }
    assert.ok(p.count('ask') >= 6);
  });

  test("the library's 60-second wait is not a round", async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => {
      if (p.count('ask') === 1) keeper.renewalResult(TOO_MANY);
    };
    open(keeper);
    await p.run(100);
    assert.ok(p.count('ask') > 5);
    assert.equal(keeper.state(), 'ok');
  });

  test('a renewal the library began by itself: one round, then the keeper goes on', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    open(keeper);
    keeper.syncChanged(connected);
    await p.run(1);
    p.stored = { kind: 'found', userId: 'user-a', expiresAt: NOW };
    p.renew = async () => {};
    keeper.renewalResult(TOO_MANY);
    keeper.renewalResult(TOO_MANY);
    await p.run(10);
    assert.equal(keeper.state(), 'ok');
    assert.equal(p.calls.filter((call) => call.startsWith('auto')).at(-1), 'auto off');
    assert.ok(p.count('health') > 0);
  });
});

describe('5. the 2 minutes', () => {
  test('healthy and nothing really tried: the message after 2 minutes', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => {};
    open(keeper);
    await p.run(119);
    assert.equal(keeper.state(), 'ok');
    await p.run(2);
    assert.equal(keeper.state(), 'not_renewed');
  });

  test('they start again when a health check fails', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => {};
    open(keeper);
    await p.run(100);
    p.health = async () => false;
    await p.run(16);
    assert.equal(keeper.state(), 'no_connection');
    p.health = async () => true;
    await p.run(100);
    assert.equal(keeper.state(), 'ok');
    await p.run(40);
    assert.equal(keeper.state(), 'not_renewed');
  });

  test("moving the phone's clock changes nothing", async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => {};
    const real = Date.now;
    let moved = 0;
    t.mock.method(Date, 'now', () => real() + moved);
    open(keeper);
    await p.run(10);
    moved = 5 * HOUR;
    await p.run(50);
    assert.equal(keeper.state(), 'ok');
    // Back, but never so far that the old token looks valid.
    moved = 0;
    await p.run(50);
    assert.equal(keeper.state(), 'ok');
    await p.run(12);
    assert.equal(keeper.state(), 'not_renewed');
  });
});

describe('6. when it counts as renewed', () => {
  async function stuck(t: TestContext) {
    const made = phone(t);
    made.p.renew = async () => {};
    open(made.keeper);
    await made.p.run(125);
    assert.equal(made.keeper.state(), 'not_renewed');
    return made;
  }

  test('a later renewal removes the message by itself', async (t) => {
    const { p, keeper } = await stuck(t);
    p.renew = async () => {
      keeper.renewalResult({ kind: 'renewed' });
      p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() + HOUR };
    };
    await p.run(16);
    assert.equal(keeper.state(), 'ok');
    assert.equal(p.count('back'), 1);
  });

  test('"Sign in again" gives no result: the stored session counts', async (t) => {
    const { p, keeper } = await stuck(t);
    p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() + HOUR };
    keeper.sessionReplaced();
    await p.run(0.1);
    assert.equal(keeper.state(), 'ok');
    assert.equal(p.count('back'), 1);
    assert.equal(p.count('auto on'), 1);
  });

  test('also when nobody told the keeper: at the next check', async (t) => {
    const { p, keeper } = await stuck(t);
    p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() + HOUR };
    await p.run(16);
    assert.equal(keeper.state(), 'ok');
  });

  test('a clock hours ahead: the new token looks expired, but the message goes and sync starts', async (t) => {
    const { p, keeper } = await stuck(t);
    p.renew = async () => {
      keeper.renewalResult({ kind: 'renewed' });
      p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() - 3 * HOUR };
    };
    await p.run(16);
    assert.equal(keeper.state(), 'ok');
    const asked = p.count('ask');
    assert.equal(p.count('back'), 1);
    assert.equal(p.count('reconnect'), 1);
    keeper.syncChanged(connected);
    await p.run(300);
    assert.equal(keeper.state(), 'ok');
    assert.equal(p.count('ask'), asked);
  });

  test('a clock hours ahead, and later renewals fail: the message comes, and goes again', async (t) => {
    for (const failure of [TOO_MANY, { kind: 'no_answer' }] as const) {
      const { p, keeper } = phone(t);
      const renewed = async () => {
        keeper.renewalResult({ kind: 'renewed' });
        p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() - 3 * HOUR };
      };
      p.renew = renewed;
      open(keeper);
      await p.run(5);
      keeper.syncChanged(connected);
      await p.run(60);
      assert.equal(keeper.state(), 'ok');
      p.renew = async () => keeper.renewalResult(failure);
      keeper.renewalResult(failure);
      await p.run(150);
      assert.equal(keeper.state(), 'not_renewed');
      p.renew = renewed;
      await p.run(16);
      assert.equal(keeper.state(), 'ok');
      t.mock.timers.reset();
    }
  });
});

describe('7. a clear refusal', () => {
  test('stops the keeper and is passed on with its code, once', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => keeper.renewalResult({ kind: 'refused', code: 'session_expired' });
    open(keeper);
    await p.run(60);
    assert.deepEqual(p.calls, ['health', 'ask', 'refused session_expired']);
    assert.equal(keeper.state(), 'ok');
  });

  test('also in the background; not after a stop', async (t) => {
    const { p, keeper } = phone(t);
    open(keeper);
    keeper.setOnScreen(false);
    keeper.renewalResult({ kind: 'refused', code: 'user_banned' });
    keeper.renewalResult({ kind: 'refused', code: 'user_banned' });
    await p.run(1);
    assert.equal(p.count('refused user_banned'), 1);
  });

  test('stopped, or stopped and started again, while the session is read: ignored', async (t) => {
    for (const again of [false, true]) {
      const { p, keeper } = phone(t);
      p.health = never;
      open(keeper);
      await p.run(1);
      keeper.renewalResult({ kind: 'refused', code: 'user_banned' });
      keeper.stop();
      if (again) keeper.start();
      await p.run(1);
      assert.equal(p.count('refused user_banned'), 0);
      t.mock.timers.reset();
    }
  });
});

describe('8. the states', () => {
  test('a short sync drop: never "no connection"', async (t) => {
    const { p, keeper } = phone(t, { valid: true, healthy: false });
    open(keeper);
    keeper.syncChanged(connected);
    await p.run(5);
    keeper.syncChanged(dropped);
    await p.run(1.5);
    keeper.syncChanged(connected);
    await p.run(60);
    assert.deepEqual(p.states, []);
  });

  test('"no connection" only after a health check has failed, until sync or Supabase is back', async (t) => {
    const { p, keeper } = phone(t, { valid: true, healthy: false });
    open(keeper);
    await p.run(1.9);
    assert.equal(keeper.state(), 'ok');
    await p.run(0.2);
    assert.equal(keeper.state(), 'no_connection');
    keeper.syncChanged(connected);
    assert.equal(keeper.state(), 'ok');
  });

  test('Supabase healthy, session valid, only sync down: not "no connection"', async (t) => {
    const { p, keeper } = phone(t, { valid: true });
    open(keeper);
    await p.run(300);
    assert.deepEqual(p.states, []);
  });
});

describe('9. the health question', () => {
  const signal = new AbortController().signal;
  const page = (body: string, status: number) => async () => new Response(body, { status });

  test('the publishable key only, and no saved answer', async () => {
    let seen: { url: string; init?: RequestInit } | null = null;
    const send = async (url: unknown, init?: RequestInit) => {
      seen = { url: String(url), init };
      return new Response(JSON.stringify({ version: 'v2.200.0', name: 'GoTrue' }));
    };
    assert.equal(await askHealth(send, ' https://p.supabase.test/ ', 'sb_publishable_x', signal), true);
    assert.deepEqual(seen, {
      url: 'https://p.supabase.test/auth/v1/health',
      init: {
        method: 'GET',
        headers: { apikey: 'sb_publishable_x', 'Cache-Control': 'no-cache' },
        cache: 'no-store',
        credentials: 'omit',
        signal,
      },
    });
  });

  test('a Wi-Fi login page answering 200, 403 or 511 is not healthy', async () => {
    for (const status of [200, 403, 511]) {
      assert.equal(await askHealth(page('<html>Wi-Fi</html>', status), 'https://p.test', 'k', signal), false);
    }
    assert.equal(await askHealth(page('{"ok":true}', 200), 'https://p.test', 'k', signal), false);
  });

  test('a Wi-Fi login page: "no connection", and the library is not asked', async (t) => {
    const { p, keeper } = phone(t);
    p.health = () => askHealth(page('<html>Wi-Fi</html>', 200), 'https://p.test', 'k', signal);
    open(keeper);
    await p.run(60);
    assert.equal(keeper.state(), 'no_connection');
    assert.equal(p.count('ask'), 0);
  });

  test('an answer after 9 seconds counts; after 10 it has failed', async (t) => {
    const { p, keeper } = phone(t);
    const after = (ms: number) => () =>
      new Promise<boolean>((resolve) => setTimeout(() => resolve(true), ms));
    p.health = after(9_000);
    open(keeper);
    await p.run(9.5);
    assert.equal(p.count('ask'), 1);
    keeper.stop();
    p.health = never;
    p.stored = { kind: 'found', userId: 'user-a', expiresAt: NOW - HOUR };
    keeper.start();
    await p.run(9.8);
    assert.equal(keeper.state(), 'ok');
    await p.run(0.4);
    assert.equal(keeper.state(), 'no_connection');
    assert.equal(p.signals.at(-1)?.aborted, true);
  });

  test('2, 4, 8, then 15 seconds, each after the last answer', async (t) => {
    const { p, keeper } = phone(t, { healthy: false });
    open(keeper);
    await p.run(45);
    assert.deepEqual(p.checkTimes, [0, 2, 6, 14, 29, 44]);
  });

  test('slow failures: the wait starts after the answer, not after the question', async (t) => {
    const { p, keeper } = phone(t);
    p.health = never;
    open(keeper);
    await p.run(40);
    assert.deepEqual(p.checkTimes, [0, 12, 26]);
  });
});

describe('10. screen on and off', () => {
  test('to the front: asked at once, and the waits begin again', async (t) => {
    const { p, keeper } = phone(t, { healthy: false });
    open(keeper);
    await p.run(20);
    keeper.setOnScreen(false);
    const before = p.count('health');
    await p.run(600);
    assert.equal(p.count('health'), before);
    keeper.setOnScreen(true);
    await p.run(2.1);
    assert.equal(p.count('health'), before + 2);
  });

  test('"active" twice, start twice: one question, one timer', async (t) => {
    const { p, keeper } = phone(t, { healthy: false });
    open(keeper);
    keeper.setOnScreen(true);
    keeper.start();
    await p.run(45);
    assert.deepEqual(p.checkTimes, [0, 2, 6, 14, 29, 44]);
    assert.equal(p.mostAtOnce, 1);
  });

  test('off and on many times with slow answers: never two questions at once', async (t) => {
    const { p, keeper } = phone(t);
    p.health = never;
    open(keeper);
    for (let i = 0; i < 20; i++) {
      keeper.setOnScreen(i % 2 === 1);
      await p.run(0.3);
    }
    await p.run(30);
    assert.equal(p.mostAtOnce, 1);
    assert.ok(p.signals.slice(0, -1).every((signal) => signal.aborted));
  });

  test('an answer from before a stop is ignored', async (t) => {
    const { p, keeper } = phone(t);
    let answer = (_: boolean) => {};
    p.health = () => new Promise((resolve) => (answer = resolve));
    open(keeper);
    await p.run(1);
    keeper.stop();
    answer(true);
    await p.run(60);
    assert.deepEqual(p.calls, ['health']);
    assert.deepEqual(p.states, []);
  });

  test('a renewal is not cut off by the background; its result still counts', async (t) => {
    const { p, keeper } = phone(t);
    let finish = () => {};
    p.renew = () => new Promise((resolve) => (finish = resolve));
    open(keeper);
    await p.run(1);
    keeper.setOnScreen(false);
    keeper.renewalResult({ kind: 'renewed' });
    p.stored = { kind: 'found', userId: 'user-a', expiresAt: Date.now() + HOUR };
    finish();
    await p.run(60);
    assert.equal(p.count('auto on'), 0);
    keeper.setOnScreen(true);
    await p.run(1);
    assert.equal(p.count('ask'), 1);
    assert.equal(p.count('back'), 1);
  });
});

describe('others', () => {
  test('a listener and a part that throw: the keeper goes on', async (t) => {
    const { p, keeper } = phone(t, { healthy: false });
    const heard: ConnectionState[] = [];
    const fail = () => {
      throw new Error('listener failed');
    };
    const stop = keeper.watch(fail);
    keeper.watch((state) => heard.push(state));
    p.health = async () => {
      throw new Error('no network');
    };
    open(keeper);
    await p.run(5);
    p.health = async () => true;
    await p.run(10);
    assert.deepEqual(heard, ['no_connection', 'ok']);
    assert.equal(p.count('back'), 1);
    stop();
  });

  test('one report per run of the app, with the code only', async (t) => {
    const { p, keeper } = phone(t);
    p.renew = async () => keeper.renewalResult(TOO_MANY);
    open(keeper);
    await p.run(30);
    p.health = async () => false;
    await p.run(20);
    p.health = async () => true;
    await p.run(60);
    assert.equal(p.states.filter((state) => state === 'not_renewed').length, 2);
    assert.deepEqual(p.reports, [{ code: 'over_request_rate_limit', status: 429 }]);
  });
});

// --- With the real library, filter and store ------------------------------------------

// endsAt: when the stored token ends. It is there before the client is made, as
// on a phone, and the app listens for sign-in events: both make the library
// ask for a renewal by itself.
function realPhone(
  t: TestContext,
  endsAt: number,
  network: { answer: (url: string) => Response | Promise<Response> },
) {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'], now: NOW });
  for (const method of ['warn', 'error'] as const) t.mock.method(console, method, () => {});
  const values = new Map([
    ['sb-project-auth-token.count', '1'],
    ['sb-project-auth-token.0', JSON.stringify(session(endsAt))],
  ]);
  const store = createSessionStore(
    {
      getItemAsync: async (key) => values.get(key) ?? null,
      setItemAsync: async (key, value) => void values.set(key, value),
      deleteItemAsync: async (key) => void values.delete(key),
    },
    'sb-project-auth-token',
  );
  const sent: string[] = [];
  const calls: string[] = [];
  const send = async (input: unknown) => {
    sent.push(String(input));
    return network.answer(String(input));
  };
  const filter = createRenewalFilter(send, (result) => keeper.renewalResult(result), false);
  const supabase = createClient('https://project.supabase.test', 'sb_publishable_fake', {
    auth: { storage: store.storage, autoRefreshToken: false, detectSessionInUrl: false },
    global: { fetch: filter.fetch },
  });
  const keeper = createConnectionKeeper({
    checkHealth: (signal) => askHealth(send, 'https://project.supabase.test', 'k', signal),
    readStoredSession: store.read,
    askForSession: () => supabase.auth.getSession(),
    setServerThere: filter.setServerThere,
    startAutoRenewal: () => supabase.auth.startAutoRefresh(),
    stopAutoRenewal: () => supabase.auth.stopAutoRefresh(),
    reconnectSync: () => calls.push('reconnect'),
    onBack: () => calls.push('back'),
    onRefused: (code) => calls.push(`refused ${code}`),
    reportNotRenewed: () => calls.push('report'),
  });
  supabase.auth.onAuthStateChange(() => {});
  return {
    supabase,
    store,
    keeper,
    calls,
    renewals: () => sent.filter((url) => url.includes('grant_type=refresh_token')).length,
    async run(seconds: number) {
      await settle();
      for (let i = 0; i < seconds; i++) {
        t.mock.timers.tick(1_000);
        await settle();
      }
    },
  };
}
const session = (endsAt: number) => ({
  access_token: 'fake-access',
  refresh_token: 'fake-refresh',
  token_type: 'bearer',
  expires_in: 3600,
  expires_at: Math.floor(endsAt / 1000),
  user: { id: 'user-a' },
});
const json = (status: number, body: object) => new Response(JSON.stringify(body), { status });
const HEALTHY = () => json(200, { version: 'v2.200.0', name: 'GoTrue' });
const isHealth = (url: string) => url.endsWith('/health');

describe('with the real library', () => {
  // 20 seconds: opened just before the signal came back.
  for (const seconds of [20, 3 * 3600]) {
    test(`${seconds} seconds offline: the renewal is sent at the first healthy check`, async (t) => {
      const network = {
        answer: (_: string): Response => {
          throw new TypeError('Network request failed');
        },
      };
      const p = realPhone(t, NOW - HOUR, network);
      open(p.keeper);
      await p.run(seconds);
      assert.equal(p.renewals(), 0);
      assert.equal(p.keeper.state(), 'no_connection');
      network.answer = (url) => (isHealth(url) ? HEALTHY() : json(200, session(Date.now() + HOUR)));
      await p.run(15);
      assert.equal(p.renewals(), 1);
      assert.equal(p.keeper.state(), 'ok');
      assert.deepEqual(p.calls, ['reconnect', 'back']);
      const stored = await p.store.read();
      assert.ok(stored.kind === 'found' && stored.expiresAt > Date.now());
    });
  }

  test('open and online for three hours: renewed by itself each hour (O11)', async (t) => {
    const p = realPhone(t, NOW + HOUR, {
      answer: (url) => (isHealth(url) ? HEALTHY() : json(200, session(Date.now() + HOUR))),
    });
    open(p.keeper);
    p.keeper.syncChanged(connected);
    await p.run(3 * 3600 + 60);
    assert.equal(p.renewals(), 3);
    assert.equal(p.keeper.state(), 'ok');
  });

  for (const status of [429, 503]) {
    test(`${status} for half an hour: an offer only, kept signed in, then renewed`, async (t) => {
      let down = true;
      const p = realPhone(t, NOW - HOUR, {
        answer: (url) =>
          isHealth(url)
            ? HEALTHY()
            : down
              ? json(status, { code: status, error_code: 'over_request_rate_limit' })
              : json(200, session(Date.now() + HOUR)),
      });
      open(p.keeper);
      // Sync is still connected: nothing takes it away.
      p.keeper.syncChanged(connected);
      await p.run(1800);
      assert.equal(p.keeper.state(), 'not_renewed');
      assert.equal((await p.store.read()).kind, 'found');
      // The library's own wait and the pause: about one request in 90 seconds.
      assert.ok(p.renewals() >= 10 && p.renewals() <= 25, `${p.renewals()} requests`);
      assert.deepEqual(p.calls, ['report']);
      down = false;
      await p.run(120);
      assert.equal(p.keeper.state(), 'ok');
      assert.deepEqual(p.calls, ['report', 'back']);
    });
  }

  test('a clear refusal: passed on, nothing asked any more', async (t) => {
    const p = realPhone(t, NOW - HOUR, {
      answer: (url) =>
        isHealth(url) ? HEALTHY() : json(400, { code: 400, error_code: 'refresh_token_not_found' }),
    });
    open(p.keeper);
    await p.run(120);
    assert.deepEqual(p.calls, ['refused refresh_token_not_found']);
    assert.equal(p.renewals(), 1);
    assert.deepEqual(await p.store.read(), { kind: 'none' });
  });

  test('"Sign in again" during a renewal, then the old one is refused: nothing happens', async (t) => {
    let refuseOld = (_: Response) => {};
    const p = realPhone(t, NOW - HOUR, {
      answer: (url) => {
        if (isHealth(url)) return HEALTHY();
        if (url.endsWith('/user')) return json(200, { id: 'user-a' });
        return new Promise((resolve) => (refuseOld = resolve));
      },
    });
    open(p.keeper);
    await p.run(2);
    assert.equal(p.renewals(), 1);

    const part = (value: object) => Buffer.from(JSON.stringify(value)).toString('base64url');
    const endsAt = Date.now() + HOUR;
    const { error } = await p.supabase.auth.setSession({
      access_token: `${part({ alg: 'none' })}.${part({ sub: 'user-a', exp: endsAt / 1000 })}.fake`,
      refresh_token: 'fake-new-refresh',
    });
    assert.equal(error, null);
    p.keeper.sessionReplaced();
    refuseOld(json(400, { code: 400, error_code: 'refresh_token_not_found' }));
    await p.run(5);

    assert.deepEqual(p.calls, ['reconnect', 'back']);
    assert.deepEqual(await p.store.read(), { kind: 'found', userId: 'user-a', expiresAt: endsAt });
    // The keeper still runs: a lost signal is noticed.
    p.keeper.syncChanged(connected);
    p.keeper.syncChanged(dropped);
    await p.run(5);
    assert.deepEqual(p.calls, ['reconnect', 'back', 'reconnect', 'back']);
  });

  // The library renews a little early, while the token still works.
  test('open and online, the early renewal is refused: passed on within 2 minutes', async (t) => {
    const p = realPhone(t, NOW + 10 * 60_000, {
      answer: (url) =>
        isHealth(url) ? HEALTHY() : json(400, { code: 400, error_code: 'session_expired' }),
    });
    open(p.keeper);
    p.keeper.syncChanged(connected);
    await p.run(7 * 60);
    assert.deepEqual(p.calls, ['back']);
    await p.run(5 * 60);
    assert.deepEqual(p.calls, ['back', 'refused session_expired']);
  });
});
