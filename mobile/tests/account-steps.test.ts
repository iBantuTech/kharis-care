// Tests for src/lib/account-steps.ts (Task 14b): sign in, sign in again, and
// sign out. Run with: npm test
// A pretend phone, fake data only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  createSignIn,
  createSignInAgain,
  createSignOut,
  createTakeOver,
  sortSignInError,
} from '../src/lib/account-steps.ts';
import type { StoredSession } from '../src/lib/session-rules.ts';

const found = (userId: string): StoredSession => ({ kind: 'found', userId, expiresAt: 1 });
const never = () => new Promise<never>(() => {});

async function settle(): Promise<void> {
  for (let i = 0; i < 6; i++) await new Promise((resolve) => setImmediate(resolve));
}

test('what a sign-in error means', () => {
  const cases: [unknown, string][] = [
    [{ code: 'invalid_credentials', status: 400 }, 'wrong'],
    [{ name: 'AuthRetryableFetchError', status: 0 }, 'no_connection'],
    [{ name: 'AuthRetryableFetchError' }, 'no_connection'],
    [{ name: 'AuthRetryableFetchError', status: 503 }, 'server'],
    [{ status: 500 }, 'server'],
    [{ code: 'over_request_rate_limit', status: 429 }, 'other'],
    [new Error('x'), 'other'],
    [null, 'other'],
  ];
  for (const [error, meaning] of cases) assert.equal(sortSignInError(error), meaning);
});

describe('sign in', () => {
  type Reply = { userId: string | null; error: unknown };

  function screen(signIn: () => Promise<Reply>) {
    const s = { there: true, told: [] as string[], result: 'waiting' as string };
    const run = createSignIn({
      signIn,
      stillSignInScreen: () => s.there,
      signedIn: (userId) => s.told.push(userId),
    });
    void run('x@test.local', 'fake').then((value) => (s.result = value));
    return s;
  }

  test('no user, an error or a throw: says so, and tells the flow nothing', async () => {
    const cases: [() => Promise<Reply>, string][] = [
      [async () => ({ userId: null, error: null }), 'other'],
      [async () => ({ userId: null, error: { status: 0 } }), 'no_connection'],
      [async () => Promise.reject(new Error('x')), 'other'],
    ];
    for (const [signIn, meaning] of cases) {
      const s = screen(signIn);
      await settle();
      assert.equal(s.result, meaning);
      assert.deepEqual(s.told, []);
    }
  });

  test('no answer: it gives up after 30 seconds', async (t) => {
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const s = screen(never);
    t.mock.timers.tick(29_900);
    await settle();
    assert.equal(s.result, 'waiting');
    t.mock.timers.tick(100);
    await settle();
    assert.equal(s.result, 'no_connection');
  });

  test('worked, and the next screen came: the flow is not told twice', async (t) => {
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const s = screen(async () => ({ userId: 'a', error: null }));
    await settle();
    s.there = false;
    t.mock.timers.tick(5_000);
    await settle();
    assert.deepEqual(s.told, []);
  });

  test('worked, but no next screen: the flow is told, then the carer', async (t) => {
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const s = screen(async () => ({ userId: 'a', error: null }));
    await settle();
    t.mock.timers.tick(5_000);
    await settle();
    assert.deepEqual(s.told, ['a']);
    assert.equal(s.result, 'waiting');
    t.mock.timers.tick(20_000);
    await settle();
    assert.equal(s.result, 'other');
  });
});

describe('making the new sign-in the app\'s own', () => {
  const USER = 'https://x.test.local/auth/v1/user';
  const RENEW = 'https://x.test.local/auth/v1/token?grant_type=refresh_token';

  function server() {
    let answer = () => {};
    const send = (() =>
      new Promise((resolve) => (answer = () => resolve({ ok: true })))) as unknown as typeof fetch;
    return { takeOver: createTakeOver(send), answer: () => answer() };
  }

  test('an answer in time is passed on', async () => {
    const { takeOver, answer } = server();
    const work = takeOver.run(takeOver.mark(), () => takeOver.fetch(USER));
    answer();
    assert.deepEqual(await work, { ok: true });
  });

  test('after a sign-out, or 15 seconds: the answer never arrives, nor does a retry', async (t) => {
    t.mock.timers.enable({ apis: ['setTimeout'] });
    for (const url of [USER, RENEW]) {
      for (const stop of ['sign-out', 'time']) {
        const { takeOver, answer } = server();
        const work = takeOver.run(takeOver.mark(), async () => {
          await assert.rejects(takeOver.fetch(url));
          await assert.rejects(takeOver.fetch(url));
          return 'nothing stored';
        });
        if (stop === 'time') t.mock.timers.tick(15_000);
        else takeOver.stop();
        answer();
        assert.equal(await work, 'nothing stored');
      }
    }
  });

  test('a sign-out between the sign-in and the hand-over: it does not start', async () => {
    const { takeOver } = server();
    const mark = takeOver.mark();
    takeOver.stop();
    await assert.rejects(takeOver.run(mark, async () => assert.fail('started')), /Stopped/);
  });

  test('other requests, and everything afterwards, are left alone', async () => {
    const { takeOver, answer } = server();
    takeOver.stop(); // Nothing is under way: does nothing.
    const work = takeOver.run(takeOver.mark(), async () => {
      takeOver.stop();
      const password = takeOver.fetch('https://x.test.local/auth/v1/token?grant_type=password');
      answer();
      await password;
    });
    await work;
    const later = takeOver.fetch(USER);
    answer();
    assert.deepEqual(await later, { ok: true });
  });
});

describe('sign in again', () => {
  function phone() {
    const calls: string[] = [];
    const p = {
      calls,
      stored: found('a') as StoredSession,
      userId: 'a' as string | null,
      error: null as unknown,
      takeOverError: null as unknown,
      elsewhere: async () => {},
    };
    const signInAgain = createSignInAgain({
      signOutFinished: async () => void calls.push('wait for sign-out'),
      signInElsewhere: async () => {
        calls.push('sign in');
        await p.elsewhere();
        return {
          userId: p.userId,
          error: p.error,
          takeOver: async () => {
            calls.push('take over');
            return p.takeOverError;
          },
          drop: () => calls.push('drop'),
        };
      },
      readStoredSignIn: async () => p.stored,
      sessionReplaced: () => calls.push('replaced'),
    });
    return { p, again: () => signInAgain('a', 'x@test.local', 'fake') };
  }
  const before = ['wait for sign-out', 'sign in'];

  test('the same person: the new session is taken over, then the keeper is told', async () => {
    for (const stored of [found('a'), { kind: 'unreadable' } as const]) {
      const { p, again } = phone();
      p.stored = stored;
      assert.equal(await again(), 'done');
      assert.deepEqual(p.calls, [...before, 'wait for sign-out', 'take over', 'replaced']);
    }
  });

  test('someone else: refused, nothing stored changes', async () => {
    const { p, again } = phone();
    p.userId = 'b';
    assert.equal(await again(), 'other_person');
    assert.deepEqual(p.calls, [...before, 'drop']);
  });

  test('signed out meanwhile, or another session there: not taken over', async () => {
    for (const stored of [{ kind: 'none' } as const, found('b')]) {
      const { p, again } = phone();
      p.stored = stored;
      assert.equal(await again(), 'signed_out');
      assert.deepEqual(p.calls, [...before, 'wait for sign-out', 'drop']);
    }
  });

  test('a wrong password, a failed take-over, a throw: the keeper is not told', async () => {
    const wrong = phone();
    wrong.p.error = { code: 'invalid_credentials' };
    assert.equal(await wrong.again(), 'wrong');
    const failed = phone();
    failed.p.takeOverError = { status: 0 };
    assert.equal(await failed.again(), 'no_connection');
    const thrown = phone();
    thrown.p.elsewhere = async () => Promise.reject(new Error('x'));
    assert.equal(await thrown.again(), 'other');
    for (const { p } of [wrong, failed, thrown]) assert.ok(!p.calls.includes('replaced'));
  });

  test('an answer after the time limit is not taken over', async (t) => {
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const { p, again } = phone();
    let answer = () => {};
    p.elsewhere = () => new Promise((resolve) => (answer = resolve));
    let result: unknown = 'waiting';
    void again().then((value) => (result = value));
    await settle();
    t.mock.timers.tick(30_000);
    await settle();
    assert.equal(result, 'no_connection');
    answer();
    await settle();
    assert.deepEqual(p.calls, [...before, 'wait for sign-out', 'drop']);
  });
});

describe('sign out', () => {
  function phone() {
    const calls: string[] = [];
    const p = {
      calls,
      prepare: async () => 0,
      gone: async () => true,
      stored: { kind: 'none' } as StoredSession,
    };
    const signOut = createSignOut({
      stopConnection: () => void calls.push('keeper off'),
      startConnection: () => void calls.push('keeper on'),
      prepareSignOut: async ({ discardDrafts }) => {
        calls.push(discardDrafts ? 'prepare, drafts go' : 'prepare');
        return p.prepare();
      },
      signOutOnThisPhone: async () => {
        calls.push('sign out');
        return p.gone();
      },
      readStoredSignIn: async () => p.stored,
      startSync: async () => void calls.push('sync on'),
      signedOut: () => void calls.push('tell the flow'),
    });
    return { p, signOut: () => signOut({ discardDrafts: false }), discard: () => signOut({ discardDrafts: true }) };
  }
  const start = ['keeper off', 'prepare'];

  test('the order', async () => {
    const { p, signOut, discard } = phone();
    assert.equal(await signOut(), 'signed_out');
    assert.deepEqual(p.calls, [...start, 'sign out', 'tell the flow']);
    p.calls.length = 0;
    await discard();
    assert.equal(p.calls[1], 'prepare, drafts go');
  });

  test('blocked: only the keeper starts again', async () => {
    const { p, signOut } = phone();
    p.prepare = async () => 2;
    assert.equal(await signOut(), 'blocked');
    assert.deepEqual(p.calls, [...start, 'keeper on']);
  });

  test('preparing throws: saving, sync and the keeper go on', async () => {
    const { p, signOut } = phone();
    p.prepare = async () => Promise.reject(new Error('x'));
    assert.equal(await signOut(), 'failed');
    assert.deepEqual(p.calls, [...start, 'sync on', 'keeper on']);
  });

  const faults = [async () => false, async () => Promise.reject(new Error('x'))];

  test('"false", but the session is gone: signed out, sync and keeper stay off', async () => {
    for (const gone of faults) {
      const { p, signOut } = phone();
      p.gone = gone;
      assert.equal(await signOut(), 'signed_out');
      assert.deepEqual(p.calls, [...start, 'sign out', 'tell the flow']);
    }
  });

  test('"false", and the session is still there: sync and the keeper go on', async () => {
    for (const gone of faults) {
      for (const stored of [found('a'), { kind: 'unreadable' } as const]) {
        const { p, signOut } = phone();
        p.gone = gone;
        p.stored = stored;
        assert.equal(await signOut(), 'failed');
        assert.deepEqual(p.calls, [...start, 'sign out', 'sync on', 'keeper on']);
      }
    }
  });
});
