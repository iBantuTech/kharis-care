// Tests for src/lib/sign-in-flow.ts (Task 14b): who gets signed out, and what
// is cleared. Run with: npm test
// A pretend phone, and the clock is run by hand. Fake data only.

import assert from 'node:assert/strict';
import { describe, test, type TestContext } from 'node:test';

import type { Identity, MembershipAnswer, SavedIdentity } from '../src/lib/identity-rules.ts';
import type { StoredSession } from '../src/lib/session-rules.ts';
import {
  createSignInFlow,
  GENERIC_PROBLEM,
  SIGN_IN_ENDED,
  SIGN_OUT_FAILED,
} from '../src/lib/sign-in-flow.ts';

const NOW = Date.parse('2026-12-26T10:00:00Z');
const HOUR = 3_600_000;
const identity = (userId: string): Identity => ({ userId, membershipId: `m-${userId}`, agencyId: 'g' });
const signedInAs = (userId: string, endsIn = HOUR): StoredSession => ({
  kind: 'found',
  userId,
  expiresAt: NOW + endsIn,
});
const problem = (name: string) => Object.assign(new Error(`words: ${name}`), { problem: name });

function phone(
  t: TestContext,
  start: { stored?: StoredSession; saved?: string | null | 'unreadable' } = {},
) {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: NOW });
  const calls: string[] = [];
  const saved = start.saved === undefined ? 'a' : start.saved;
  const p = {
    calls,
    screens: [] as string[],
    stored: start.stored ?? signedInAs('a'),
    saved: (saved === null
      ? { kind: 'none' }
      : saved === 'unreadable'
        ? { kind: 'unreadable' }
        : { kind: 'found', identity: identity(saved) }) as SavedIdentity,
    chosen: false,
    // clearLocalData(): 'refuses' while a record exists only on the phone.
    clear: 'empties' as 'empties' | 'keeps' | 'refuses',
    signOutWorks: true,
    // "Sign in again" under way: what it will store.
    signInAgain: null as StoredSession | null,
    resolve: (async (userId) => identity(userId)) as (userId: string) => Promise<Identity>,
    check: (async () => 'active') as () => Promise<MembershipAnswer['kind']>,
    send: async () => {},
    count: (name: string) => calls.filter((call) => call.startsWith(name)).length,
    // Everything that removes something.
    removed: () => calls.filter((c) => /^(clear|sign out|delete copy)/.test(c)),
    async run(seconds = 2) {
      for (let i = 0; i < seconds * 10; i++) {
        for (let j = 0; j < 4; j++) await new Promise((resolve) => setImmediate(resolve));
        t.mock.timers.tick(100);
      }
      for (let j = 0; j < 4; j++) await new Promise((resolve) => setImmediate(resolve));
    },
  };
  // The new session of a "Sign in again" that nobody stopped.
  const arrive = () => {
    if (p.signInAgain) p.stored = p.signInAgain;
  };
  const flow = createSignInFlow({
    readStoredSignIn: async () => {
      const stored = p.stored;
      arrive(); // Just after the read: too late to be seen by it.
      return stored;
    },
    readSavedIdentity: async () => p.saved,
    resolveIdentity: async (userId) => {
      calls.push(`resolve ${userId}`);
      const found = await p.resolve(userId);
      p.saved = { kind: 'found', identity: found };
      return found;
    },
    checkMembership: async () => {
      calls.push('check');
      return p.check();
    },
    notActiveMessage: 'words: not_active',
    sendBeforeSignOut: async () => {
      calls.push('send');
      await p.send();
    },
    clearIdentity: async () => {
      calls.push('delete copy');
      p.saved = { kind: 'none' };
    },
    startSync: async () => void calls.push('sync on'),
    stopSync: async () => {
      calls.push('sync off');
      arrive();
    },
    clearLocalData: async ({ keepHeld }) => {
      calls.push(keepHeld ? 'clear, keep held' : 'clear all');
      if (p.clear === 'refuses') throw new Error('records waiting');
      return p.clear === 'keeps';
    },
    wasSignOutChosen: () => p.chosen,
    startConnection: () => void calls.push('keeper on'),
    stopConnection: () => void calls.push('keeper off'),
    signOutOnThisPhone: async () => {
      calls.push('sign out');
      if (p.signOutWorks) p.stored = { kind: 'none' };
      return p.signOutWorks;
    },
    stopSignIns: () => {
      calls.push('stop sign-ins');
      p.signInAgain = null;
    },
    setReportIdentity: (who) => void calls.push(who ? `report as ${who.userId}` : 'report as nobody'),
  });
  flow.watch(() => p.screens.push(flow.view().screen));
  return { p, flow };
}

async function opened(t: TestContext, start?: Parameters<typeof phone>[1]) {
  const made = phone(t, start);
  made.flow.open();
  await made.p.run();
  made.p.calls.length = 0;
  made.p.screens.length = 0;
  return made;
}

const notReady = (name: string) => ({ screen: 'not_ready', message: `words: ${name}`, busy: false });

describe('opening the app', () => {
  test('expired, no signal: opens at once with the copy, asks nobody', async (t) => {
    const { p, flow } = phone(t, { stored: signedInAs('a', -72 * HOUR) });
    flow.open();
    await p.run();
    assert.deepEqual(p.calls, ['keeper on', 'report as a', 'sync on']);
    assert.deepEqual(p.screens, ['open']);
  });

  test('still valid: the keeper first, then the check, then open', async (t) => {
    const { p, flow } = phone(t);
    flow.open();
    flow.open();
    await p.run();
    assert.deepEqual(p.calls, ['keeper on', 'resolve a', 'report as a', 'sync on']);
    assert.deepEqual(p.screens, ['open']);
  });

  test('nobody signed in: finishes a sign-out that was cut off, keeps what is held', async (t) => {
    for (const [clear, calls] of [
      ['empties', ['clear, keep held', 'delete copy']],
      ['keeps', ['clear, keep held']],
      ['refuses', ['clear, keep held']],
    ] as const) {
      const { p, flow } = phone(t, { stored: { kind: 'none' } });
      p.clear = clear;
      flow.open();
      await p.run();
      assert.deepEqual(p.calls, calls);
      assert.deepEqual(flow.view(), { screen: 'sign_in', notice: null });
      t.mock.timers.reset();
    }
  });

  test('a sign-in that cannot be read: read three times, then sign in, nothing cleared', async (t) => {
    const { p, flow } = phone(t, { stored: { kind: 'unreadable' } });
    flow.open();
    await p.run(0.4);
    assert.equal(flow.view().screen, 'starting');
    await p.run();
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: null });
    assert.deepEqual(p.calls, []);
  });

  test('readable at the second try: opens', async (t) => {
    const { p, flow } = phone(t, { stored: { kind: 'unreadable' } });
    flow.open();
    await p.run(0.3);
    p.stored = signedInAs('a');
    await p.run();
    assert.equal(flow.view().screen, 'open');
  });

  for (const saved of [null, 'b', 'unreadable'] as const) {
    test(`signed in, copy: ${saved}. Not checked: not ready, nothing removed`, async (t) => {
      const { p, flow } = phone(t, { saved });
      p.resolve = async () => Promise.reject(problem('not_checked'));
      flow.open();
      await p.run();
      assert.deepEqual(flow.view(), notReady('not_checked'));
      assert.deepEqual(p.removed(), []);
      assert.equal(p.count('sync on'), 0);
    });
  }
});

describe('a new sign-in', () => {
  test('the keeper starts before the identity is asked for', async (t) => {
    const { p, flow } = await opened(t, { stored: { kind: 'none' }, saved: null });
    p.stored = signedInAs('a');
    flow.signedIn('a');
    await p.run();
    assert.deepEqual(p.calls, ['keeper on', 'resolve a', 'report as a', 'sync on']);
    assert.deepEqual(p.screens, ['loading', 'open']);
  });

  test('Supabase says it again: nothing is done twice', async (t) => {
    const { p, flow } = await opened(t);
    flow.signedIn('a');
    await p.run();
    assert.equal(p.count('resolve') + p.count('sync'), 0);
    assert.deepEqual(p.screens, []);
  });

  test('an old message, after they signed out: ignored', async (t) => {
    const { p, flow } = await opened(t, { stored: { kind: 'none' }, saved: null });
    flow.signedIn('a');
    await p.run();
    assert.deepEqual(p.calls, []);
  });

  for (const name of ['not_active', 'other_user_notes']) {
    test(`another person, refused (${name}): the previous carer's data is not touched`, async (t) => {
      const { p, flow } = await opened(t, { stored: { kind: 'none' }, saved: 'a' });
      p.saved = { kind: 'found', identity: identity('a') };
      p.stored = signedInAs('b');
      p.resolve = async () => Promise.reject(problem(name));
      flow.signedIn('b');
      await p.run();
      assert.deepEqual(p.removed(), ['sign out']);
      assert.deepEqual(p.saved, { kind: 'found', identity: identity('a') });
      assert.deepEqual(flow.view(), { screen: 'sign_in', notice: `words: ${name}` });
      // Supabase's own message about it changes nothing.
      flow.signedOut();
      await p.run();
      assert.deepEqual(p.removed(), ['sign out']);
    });
  }

  test('the same person, no longer active: signed out, held records and drafts stay', async (t) => {
    const { p, flow } = phone(t);
    p.clear = 'keeps';
    p.resolve = async () => Promise.reject(problem('not_active'));
    flow.open();
    await p.run();
    assert.deepEqual(p.removed(), ['sign out', 'clear, keep held']);
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: 'words: not_active' });
  });
});

describe('not ready', () => {
  async function waiting(t: TestContext, name = 'not_checked') {
    const made = phone(t, { saved: null });
    const { p, flow } = made;
    const works = p.resolve;
    p.resolve = async () => Promise.reject(name === 'fault' ? new Error('secret') : problem(name));
    flow.open();
    await p.run();
    p.calls.length = 0;
    p.screens.length = 0;
    return { ...made, works };
  }

  for (const name of ['not_checked', 'storage']) {
    test(`${name}: never signed out, nothing cleared; "Try again" works`, async (t) => {
      const { p, flow, works } = await waiting(t, name);
      assert.deepEqual(flow.view(), notReady(name));
      flow.tryAgain();
      await p.run();
      assert.deepEqual(flow.view(), notReady(name));
      p.resolve = works;
      flow.tryAgain();
      await p.run();
      assert.equal(flow.view().screen, 'open');
      assert.deepEqual(p.removed(), []);
      // The buttons are off meanwhile. No loading screen in between.
      assert.deepEqual(p.screens, ['not_ready', 'not_ready', 'not_ready', 'open']);
    });
  }

  test('an unknown fault: the general words, never the error text', async (t) => {
    const { flow } = await waiting(t, 'fault');
    assert.deepEqual(flow.view(), { screen: 'not_ready', message: GENERIC_PROBLEM, busy: false });
  });

  test('"we are back" tries again by itself, also when it came during the first try', async (t) => {
    const { p, flow, works } = await waiting(t);
    let fail = (_: Error) => {};
    p.resolve = () => new Promise((_, reject) => (fail = reject));
    flow.tryAgain();
    await p.run();
    flow.back();
    flow.back();
    await p.run();
    assert.equal(p.count('resolve'), 1);
    p.resolve = works;
    fail(problem('not_checked'));
    await p.run();
    assert.equal(p.count('resolve'), 2);
    assert.equal(flow.view().screen, 'open');
  });

  test('"Sign out": the wrong account can leave; nothing is cleared', async (t) => {
    const { p, flow } = await waiting(t);
    flow.leave();
    await p.run();
    assert.deepEqual(p.calls, ['keeper off', 'sign out']);
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: null });
    flow.signedOut();
    await p.run();
    assert.deepEqual(p.removed(), ['sign out']);
  });

  test('"Sign out" fails: says so, and the keeper runs again', async (t) => {
    const { p, flow } = await waiting(t);
    p.signOutWorks = false;
    flow.leave();
    await p.run();
    assert.deepEqual(p.calls, ['keeper off', 'sign out', 'keeper on']);
    assert.deepEqual(flow.view(), { screen: 'not_ready', message: SIGN_OUT_FAILED, busy: false });
  });
});

describe('not ready: more', () => {
  test('a step that throws: the buttons work again', async (t) => {
    const { p, flow } = phone(t, { saved: null });
    const works = p.resolve;
    p.resolve = async () => Promise.reject(problem('not_checked'));
    flow.open();
    await p.run();
    // Refused, and then a fault while signing out.
    p.resolve = async () => Promise.reject(problem('not_active'));
    const saved = p.saved;
    Object.defineProperty(p, 'saved', {
      configurable: true,
      get: () => {
        throw new Error('fault');
      },
    });
    flow.tryAgain();
    await p.run();
    assert.deepEqual(flow.view(), { screen: 'not_ready', message: GENERIC_PROBLEM, busy: false });

    Object.defineProperty(p, 'saved', { configurable: true, writable: true, value: saved });
    p.stored = signedInAs('a');
    p.resolve = works;
    flow.tryAgain();
    await p.run();
    assert.equal(flow.view().screen, 'open');
  });

  for (const how of ['signedOut', 'refused'] as const) {
    test(`the mark of an earlier sign-out is not theirs (${how}): kept, with the notice`, async (t) => {
      // The carer's own copy is there, but could not be read at first.
      const { p, flow } = phone(t, { saved: 'unreadable' });
      p.chosen = true;
      p.clear = 'keeps';
      p.resolve = async () => Promise.reject(problem('not_checked'));
      flow.open();
      await p.run();
      p.calls.length = 0;
      p.saved = { kind: 'found', identity: identity('a') };
      p.stored = { kind: 'none' };
      flow[how]();
      await p.run();
      assert.deepEqual(p.removed().filter((call) => call !== 'sign out'), ['clear, keep held']);
      assert.deepEqual(flow.view(), { screen: 'sign_in', notice: SIGN_IN_ENDED });
    });
  }
});

describe('"we are back" while the app is open', () => {
  test('a quiet check: the screen never changes', async (t) => {
    const { p, flow } = await opened(t);
    flow.back();
    await p.run();
    flow.back();
    await p.run();
    assert.deepEqual(p.calls, ['check', 'check']);
    assert.deepEqual(p.screens, []);
  });

  test('never two checks at once; many short drops give one more', async (t) => {
    const { p, flow } = await opened(t);
    let answer = (_: 'active') => {};
    p.check = () => new Promise((resolve) => (answer = resolve));
    flow.back();
    await p.run();
    for (let i = 0; i < 5; i++) flow.back();
    await p.run();
    assert.equal(p.count('check'), 1);
    answer('active');
    await p.run();
    assert.equal(p.count('check'), 2);
  });

  test('no clear answer: asked again every 30 seconds, until there is one', async (t) => {
    const { p, flow } = await opened(t);
    p.check = async () => 'not_checked';
    flow.back();
    await p.run(29);
    assert.equal(p.count('check'), 1);
    await p.run(32);
    assert.equal(p.count('check'), 3);
    p.check = async () => 'not_active';
    await p.run(32);
    assert.equal(p.count('check'), 4);
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: 'words: not_active' });
    await p.run(35);
    assert.equal(p.count('check'), 4);
  });

  test('three times "we are back" without a clear answer: one repeat, not three', async (t) => {
    const { p, flow } = await opened(t);
    p.check = async () => 'not_checked';
    for (let i = 0; i < 3; i++) {
      flow.back();
      await p.run(1);
    }
    assert.equal(p.count('check'), 3);
    await p.run(32);
    assert.equal(p.count('check'), 4);
  });

  test('a check cut off by a sign-out leaves no repeat, for the next person or the same', async (t) => {
    for (const next of ['b', 'a']) {
      const { p, flow } = await opened(t);
      p.check = () => new Promise(() => {});
      flow.back();
      await p.run();
      p.chosen = true;
      p.stored = { kind: 'none' };
      flow.signedOut();
      await p.run();
      p.chosen = false;
      p.stored = signedInAs(next);
      flow.signedIn(next);
      await p.run(35);
      assert.equal(flow.view().screen, 'open');
      assert.equal(p.count('check'), 1);
      t.mock.timers.reset();
    }
  });

  test('a check cut off by "signed in" again is asked again; not after a sign-out', async (t) => {
    const { p, flow } = await opened(t);
    p.check = () => new Promise(() => {});
    flow.back();
    await p.run();
    flow.signedIn('a');
    await p.run(32);
    assert.equal(p.count('check'), 2);
    p.chosen = true;
    p.stored = { kind: 'none' };
    flow.signedOut();
    await p.run(35);
    assert.equal(p.count('check'), 2);
  });

  test('not active: send first with the keeper on, then sign out; held records stay', async (t) => {
    const { p, flow } = await opened(t);
    p.check = async () => 'not_active';
    p.clear = 'refuses';
    flow.back();
    await p.run();
    const expected = ['check', 'send', 'keeper off', 'report as nobody', 'sync off'];
    assert.deepEqual(p.calls, [...expected, 'sign out', 'clear, keep held']);
    assert.deepEqual(p.screens, ['loading', 'sign_in']);
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: 'words: not_active' });
  });

  test('nobody signed in any more when its turn comes: nothing', async (t) => {
    const { p, flow } = await opened(t);
    p.chosen = true;
    p.stored = { kind: 'none' };
    flow.signedOut();
    flow.back();
    await p.run();
    assert.equal(p.count('check'), 0);
  });

  test('a sign-out does not wait for a slow check, and its late answer does nothing', async (t) => {
    const { p, flow } = await opened(t);
    let answer = (_: 'not_active') => {};
    p.check = () => new Promise((resolve) => (answer = resolve));
    flow.back();
    await p.run();
    p.chosen = true;
    p.stored = { kind: 'none' };
    flow.signedOut();
    await p.run();
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: null });
    const before = p.calls.length;
    answer('not_active');
    await p.run();
    assert.equal(p.calls.length, before);
  });
});

describe('signing out', () => {
  test('chosen by the carer: everything goes', async (t) => {
    const { p, flow } = await opened(t);
    p.chosen = true;
    p.stored = { kind: 'none' };
    // Supabase's message and the screen's own.
    flow.signedOut();
    flow.signedOut();
    await p.run();
    assert.deepEqual(p.removed(), ['clear all', 'delete copy']);
    assert.deepEqual(p.screens, ['loading', 'sign_in']);
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: null });
  });

  for (const stored of [signedInAs('a'), signedInAs('a', -HOUR), { kind: 'unreadable' } as const]) {
    test(`the message alone, while a session is stored (${JSON.stringify(stored)}): nothing`, async (t) => {
      const { p, flow } = await opened(t);
      p.stored = stored;
      p.chosen = true;
      flow.signedOut();
      await p.run();
      assert.deepEqual(p.calls, []);
      assert.equal(flow.view().screen, 'open');
    });
  }
});

describe('the server ended the sign-in', () => {
  const ended = { screen: 'sign_in', notice: SIGN_IN_ENDED };

  // The library has removed the session already, or a few seconds were left.
  for (const stored of [{ kind: 'none' } as const, signedInAs('a', 5_000), signedInAs('a', -HOUR)]) {
    test(`stored: ${JSON.stringify(stored)}. Sign-in screen, never as a chosen sign-out`, async (t) => {
      const { p, flow } = await opened(t);
      p.stored = stored;
      p.clear = 'keeps';
      flow.refused();
      flow.signedOut();
      await p.run();
      assert.deepEqual(p.removed(), ['sign out', 'clear, keep held']);
      assert.deepEqual(p.saved, { kind: 'found', identity: identity('a') });
      assert.deepEqual(flow.view(), ended);
    });
  }

  test("Supabase's message comes first: the same result", async (t) => {
    const { p, flow } = await opened(t);
    p.stored = { kind: 'none' };
    p.clear = 'refuses';
    flow.signedOut();
    flow.refused();
    await p.run();
    assert.deepEqual(p.removed(), ['clear, keep held']);
    assert.deepEqual(flow.view(), ended);
  });

  test('the session cannot be removed: sign-in screen, and nothing is cleared', async (t) => {
    const { p, flow } = await opened(t);
    p.stored = signedInAs('a', 5_000);
    p.signOutWorks = false;
    flow.refused();
    await p.run();
    assert.deepEqual(p.removed(), ['sign out']);
    assert.deepEqual(flow.view(), ended);
  });

  test('"Sign in again" was quicker: the keeper runs again, nothing else', async (t) => {
    const { p, flow } = await opened(t);
    flow.refused();
    await p.run();
    assert.deepEqual(p.calls, ['stop sign-ins', 'keeper on']);
    assert.equal(flow.view().screen, 'open');
  });

  test('"Sign in again" was slower: stopped first, so no new session is ever removed', async (t) => {
    const { p, flow } = await opened(t);
    p.stored = signedInAs('a', -HOUR);
    p.signInAgain = signedInAs('a');
    const removed: StoredSession[] = [];
    const push = p.calls.push.bind(p.calls);
    p.calls.push = (...names: string[]) => {
      if (names[0] === 'sign out') removed.push(p.stored);
      return push(...names);
    };
    flow.refused();
    await p.run();
    assert.deepEqual(removed, [signedInAs('a', -HOUR)]);
    assert.deepEqual(flow.view(), { screen: 'sign_in', notice: SIGN_IN_ENDED });
  });

  test("during the carer's own sign-out: that one goes on", async (t) => {
    const { p, flow } = await opened(t);
    p.chosen = true;
    p.stored = signedInAs('a', 5_000);
    flow.refused();
    await p.run();
    assert.deepEqual(p.calls, []);
  });
});

test('a fault nobody expected never leaves the splash or the loading screen up', async (t) => {
  const { p, flow } = phone(t, { stored: signedInAs('a', -HOUR) });
  const broken = p.run;
  Object.defineProperty(p, 'saved', {
    get: () => {
      throw new Error('fault');
    },
  });
  flow.open();
  await broken();
  assert.deepEqual(flow.view(), { screen: 'sign_in', notice: GENERIC_PROBLEM });
});
