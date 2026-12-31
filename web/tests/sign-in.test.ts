// Signing in and out with several tabs on one store (Task 19b, lib/sign-in.ts).
//
// Two or three tabs share one store and Node's own lock (the same kind as the
// browser's). The server is a fake behind the REAL Supabase package. Fake
// people only.

import assert from 'node:assert/strict';
import { beforeEach, describe, it } from 'node:test';

import type { SupabaseClient } from '@supabase/supabase-js';

import { CURRENT, createSignIn, ENTRY, LAST, type Left, type Store } from '../lib/sign-in.ts';
import { browserLock, createServer, watchTab } from '../lib/supabase.ts';
import { createFakeServer, type FakeServer } from './fake-server.ts';

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const START = Date.parse('2026-12-31T09:00:00Z');
const LIMITS = { signIn: 1000, renew: 1000, signOut: 100 };

let server: FakeServer;
let stored: Map<string, string>;
let wall: number;
let names: number;

beforeEach(() => {
  server = createFakeServer();
  stored = new Map();
  wall = START;
  names = 0;
});

const pass = (ms: number) => {
  wall += ms;
};

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

// Until the server has got the question.
async function asked(what: 'password' | 'renew' | 'logout' | 'rpc'): Promise<void> {
  while (server.count(what) === 0) await wait(1);
}

// Until everything that waits for the lock is done.
const lockFree = () => browserLock(navigator.locks, 5000)(async () => {});

type TabOptions = { hidden?: boolean; store?: Partial<Store>; noLock?: boolean };

// One tab. `events`: what happened, in order, also what the server got.
function openTab({ hidden = false, store = {}, noLock = false }: TabOptions = {}) {
  const events: string[] = [];
  const left: { why: Left; adding: boolean }[] = [];
  let connections = 0;
  let look = () => {};
  const looked = new Promise<void>((resolve) => {
    look = resolve;
  });

  // As in a browser: once the page is left, it asks nothing more and hears
  // nothing more.
  const gone = new Promise<never>(() => {});
  const send: typeof fetch = async (input, init) => {
    if (left.length > 0) return gone;
    const response = await server.fetch(input, init);
    return left.length > 0 ? gone : response;
  };
  const real = createServer('http://fake.local', 'sb_publishable_fake', send);
  const tab = createSignIn<SupabaseClient>(
    {
      server: {
        signIn: real.signIn,
        renew: real.renew,
        end: (token, stop) => {
          if (left.length === 0) events.push('tell the server');
          return real.end(token, stop);
        },
        connect: (token) => {
          connections += 1;
          return real.connect(token);
        },
      },
      store: {
        get: (key) => stored.get(key) ?? null,
        set: (key, value) => void stored.set(key, value),
        remove: (key) => {
          events.push('delete');
          stored.delete(key);
        },
        keys: () => [...stored.keys()],
        ...store,
      },
      lock: noLock ? null : browserLock(navigator.locks, 5000),
      page: {
        seen: () => (hidden ? looked : Promise.resolve()),
        blank: () => void events.push('blank'),
        leave: (why, adding) => {
          events.push('leave');
          left.push({ why, adding });
        },
      },
      now: () => ({ wall, steady: wall - START }),
      newName: () => `name-${(names += 1)}`,
    },
    LIMITS,
  );
  return { ...tab, events, left, connections: () => connections, look: () => look() };
}

type Tab = ReturnType<typeof openTab>;

async function signedInTab(who = 'a'): Promise<Tab> {
  const tab = openTab();
  assert.deepEqual(await tab.signIn(`${who}@test.local`, 'right'), { kind: 'signed_in' });
  return tab;
}

// Reads a day the way a page will: ready, the call, check, show.
async function show(tab: Tab): Promise<string> {
  const ready = await tab.ready();
  if (ready.kind === 'not_sent') return ready.why;
  const { data, status } = await ready.connection.rpc('list_visits', {});
  if (!tab.check()) return 'not shown';
  return status === 200 ? data : `status ${status}`;
}

const entryKeys = () => [...stored.keys()].filter((key) => key.startsWith(ENTRY));
const entry = (name: string) => JSON.parse(stored.get(ENTRY + name) ?? 'null');

describe('signing in', () => {
  it('stores the sign-in, its name and the last activity, and nothing else', async () => {
    const tab = await signedInTab();
    assert.equal(tab.signedIn(), true);
    assert.deepEqual([...stored.keys()].sort(), [CURRENT, `${ENTRY}name-1`, `${LAST}name-1`].sort());
    assert.deepEqual(Object.keys(entry('name-1')).sort(), [
      'accessToken',
      'expiresAt',
      'refreshToken',
      'userId',
    ]);
    assert.equal([...stored.values()].join().includes('test.local'), false);
    assert.equal(await show(tab), 'visits of a');
  });

  it('gives each problem its own answer, and stores nothing', async () => {
    const tab = openTab();
    assert.deepEqual(await tab.signIn('a@test.local', 'wrong'), { kind: 'wrong' });
    server.answerNext('password', 'too_many');
    assert.deepEqual(await tab.signIn('a@test.local', 'right'), { kind: 'too_many' });
    server.answerNext('password', 'never');
    assert.deepEqual(await tab.signIn('a@test.local', 'right'), { kind: 'no_connection' });
    assert.equal(stored.size, 0);
    assert.deepEqual(await tab.signIn('a@test.local', 'right'), { kind: 'signed_in' });
  });

  it('a new name every time', async () => {
    const first = await signedInTab();
    await first.signOut();
    await signedInTab();
    assert.equal(stored.get(CURRENT), 'name-2');
  });

  it('without storage or without a lock: refused before the password is sent', async () => {
    const refuse = () => {
      throw new Error('refused');
    };
    const noStore = openTab({ store: { get: refuse, set: refuse, remove: refuse, keys: refuse } });
    for (const tab of [noStore, openTab({ noLock: true })]) {
      assert.deepEqual(await tab.signIn('a@test.local', 'right'), { kind: 'unusable' });
      assert.equal(tab.signedIn(), false);
      assert.deepEqual(await tab.ready(), { kind: 'not_sent', why: 'sign_in_ended' });
    }
    assert.deepEqual(server.requests, []);
  });

  it('storage that is full halfway leaves nothing behind, here or on the server', async () => {
    const tab = openTab({
      store: {
        set: (key, value) => {
          if (key === CURRENT) throw new Error('full');
          stored.set(key, value);
        },
      },
    });
    assert.deepEqual(await tab.signIn('a@test.local', 'right'), { kind: 'unusable' });
    assert.equal(stored.size, 0);
    assert.deepEqual(server.openSessions(), []);
  });
});

describe('when the page opens', () => {
  it('goes on with the stored sign-in, also after a browser refresh', async () => {
    await signedInTab();
    pass(29 * MINUTE);
    const tab = openTab();
    assert.equal(tab.signedIn(), true);
    assert.equal(tab.watch(), 'warn');
    assert.equal(await show(tab), 'visits of a');
  });

  const badTimes: [string, string | null][] = [
    ['too old', String(START - 30 * MINUTE)],
    ['missing', null],
    ['damaged', 'soon'],
    ['in the future', String(START + 5 * MINUTE)],
  ];
  for (const [what, time] of badTimes) {
    it(`the last activity is ${what}: deleted, and no connection is made`, async () => {
      await signedInTab();
      if (time === null) stored.delete(`${LAST}name-1`);
      else stored.set(`${LAST}name-1`, time);
      const tab = openTab();
      assert.equal(stored.size, 0);
      assert.equal(tab.signedIn(), false);
      assert.deepEqual(await tab.ready(), { kind: 'not_sent', why: 'sign_in_ended' });
      assert.equal(tab.connections(), 0);
    });
  }

  it('a damaged sign-in is deleted', async () => {
    for (const damaged of ['{', 'null', '{"accessToken":"a"}']) {
      await signedInTab();
      stored.set(ENTRY + stored.get(CURRENT), damaged);
      assert.equal(openTab().signedIn(), false);
      assert.equal(stored.size, 0);
    }
  });

  it('a closed tab that is opened again after Sign out is not signed in', async () => {
    await signedInTab();
    const other = openTab();
    await other.signOut();
    assert.equal(openTab().signedIn(), false);
  });
});

describe('renewing', () => {
  it('two tabs at the same moment: one renews, both stay signed in', async () => {
    for (const order of ['refusal first', 'refusal last'] as const) {
      stored.clear();
      server = createFakeServer();
      const a = await signedInTab();
      const b = openTab();
      a.activity();
      pass(20 * MINUTE);
      a.activity();
      server.expireAccess();
      stored.set(ENTRY + stored.get(CURRENT), expired());
      // Only matters when both ask: then one of them is refused.
      server.renewalOrder(order);
      assert.deepEqual(await Promise.all([show(a), show(b)]), ['visits of a', 'visits of a']);
      assert.equal(server.count('renew'), 1);
      assert.equal(a.signedIn() && b.signedIn(), true);
    }
  });

  // The stored sign-in, as if its hour were over.
  const expired = () =>
    JSON.stringify({ ...entry(stored.get(CURRENT) ?? ''), expiresAt: wall - 1000 });
  const letItExpire = () => {
    server.expireAccess();
    stored.set(ENTRY + stored.get(CURRENT), expired());
  };

  it('uses the renewed sign-in for the call and stores it', async () => {
    const tab = await signedInTab();
    const before = entry('name-1').refreshToken;
    letItExpire();
    assert.equal(await show(tab), 'visits of a');
    assert.notEqual(entry('name-1').refreshToken, before);
    assert.equal(entry('name-1').expiresAt, wall + HOUR);
  });

  it('a clear refusal ends the sign-in', async () => {
    const tab = await signedInTab();
    letItExpire();
    server.answerNext('renew', 'refused');
    assert.equal(await show(tab), 'sign_in_ended');
    assert.equal(stored.size, 0);
    await wait(LIMITS.signOut * 2);
    assert.deepEqual(tab.left, [{ why: 'ended', adding: false }]);
    assert.equal(server.count('rpc'), 0);
  });

  for (const unclear of ['too_many', 'login_page', 'offline', 'never'] as const) {
    it(`no clear answer (${unclear}): not sent, still signed in, and the next try asks again`, async () => {
      const tab = await signedInTab();
      letItExpire();
      server.answerNext('renew', unclear, 20);
      assert.equal(await show(tab), 'no_connection');
      assert.equal(server.count('rpc'), 0, 'a call went out without a sign-in');
      assert.equal(tab.signedIn(), true);
      server.answerNext('renew', 'normal');
      assert.equal(await show(tab), 'visits of a');
    });
  }

  it('the 30 minutes end during a renewal: no call goes out', async () => {
    const tab = await signedInTab();
    letItExpire();
    const release = server.holdNext('renew');
    const showing = show(tab);
    await asked('renew');
    pass(31 * MINUTE);
    release();
    assert.equal(await showing, 'sign_in_ended');
    assert.equal(server.count('rpc'), 0);
    assert.equal(stored.size, 0);
    await wait(LIMITS.signOut * 2);
    // The old token is dead: only the renewed one can end the session.
    assert.deepEqual(server.openSessions(), []);
    assert.deepEqual(tab.left, [{ why: 'idle', adding: false }]);
  });

  // Almost an hour old: the server still takes the old access token.
  const letItNearlyExpire = () => stored.set(ENTRY + stored.get(CURRENT), expired());

  it('a sign-out during a renewal: nothing is stored again, from any tab', async () => {
    for (const who of ['the same tab', 'another tab']) {
      stored.clear();
      server = createFakeServer();
      const a = await signedInTab();
      const written: string[] = [];
      const b = openTab({
        store: {
          set: (key, value) => {
            written.push(key);
            stored.set(key, value);
          },
        },
      });
      letItNearlyExpire();
      const release = server.holdNext('renew');
      const showing = show(b);
      await asked('renew');
      const out = (who === 'the same tab' ? b : a).signOut();
      // At once: it does not wait for the lock that b holds.
      assert.equal(stored.size, 0, who);
      release();
      // The other tab has left its page: nobody waits for its answer any more.
      if (who === 'the same tab') assert.equal(await showing, 'sign_in_ended');
      else assert.equal(b.check(), false);
      await out;
      await lockFree();
      assert.deepEqual(written, [], who);
      assert.equal(stored.size, 0, who);
      await wait(LIMITS.signOut);
      assert.deepEqual(server.openSessions(), [], who);
    }
  });

  it('a sign-out between the check and the storing: the leftover is deleted', async () => {
    const a = await signedInTab();
    let signOut = () => {};
    const b = openTab({
      store: {
        set: (key, value) => {
          // Another tab is faster by one step.
          if (key.startsWith(ENTRY)) signOut();
          stored.set(key, value);
        },
      },
    });
    signOut = () => void a.signOut();
    letItExpire();
    assert.equal(await show(b), 'sign_in_ended');
    assert.equal(stored.size, 0);
  });

  it('a late renewal never touches the sign-in of a new person', async () => {
    await signedInTab();
    const fresh = new Map([
      [CURRENT, 'new'],
      [`${ENTRY}new`, stored.get(`${ENTRY}name-1`) ?? ''],
      [`${LAST}new`, String(wall)],
    ]);
    const late = openTab({
      store: {
        set: (key, value) => {
          // Meanwhile: signed out, and the new person's sign-in is stored.
          if (key.startsWith(ENTRY)) {
            stored.clear();
            for (const [k, v] of fresh) stored.set(k, v);
          }
          stored.set(key, value);
        },
      },
    });
    letItExpire();
    assert.equal(await show(late), 'sign_in_ended');
    assert.deepEqual(stored, fresh);
  });

  it('a renewal that cannot be stored ends the sign-in', async () => {
    await signedInTab();
    const tab = openTab({
      store: {
        set: () => {
          throw new Error('full');
        },
      },
    });
    letItExpire();
    assert.equal(await show(tab), 'sign_in_ended');
    assert.equal(stored.size, 0);
  });
});

describe('two people sign in at once', () => {
  it('the first one stored wins; the other session, and only that, is ended', async () => {
    const a = openTab();
    const b = openTab();
    const release = server.holdNext('password');
    const slow = b.signIn('b@test.local', 'right');
    await asked('password');
    assert.deepEqual(await a.signIn('a@test.local', 'right'), { kind: 'signed_in' });
    // The browser tells b that the store has changed. It may not leave yet.
    assert.equal(b.check(), false);
    release();
    assert.deepEqual(await slow, { kind: 'left' });
    assert.equal(b.signedIn(), false);
    assert.ok(b.events.indexOf('tell the server') < b.events.indexOf('leave'));
    assert.deepEqual(b.left, [{ why: 'new_sign_in', adding: false }]);
    assert.deepEqual(server.openSessions(), ['a']);
    assert.equal(await show(a), 'visits of a');
  });

  it('a sign-in that fails while somebody else signs in: the page is loaded again', async () => {
    const a = openTab();
    const b = openTab();
    const release = server.holdNext('password');
    const slow = b.signIn('b@test.local', 'wrong');
    await asked('password');
    await a.signIn('a@test.local', 'right');
    assert.equal(b.check(), false);
    release();
    assert.deepEqual(await slow, { kind: 'left' });
    assert.deepEqual(b.left, [{ why: 'new_sign_in', adding: false }]);
    assert.deepEqual(server.openSessions(), ['a']);
  });

  it('the first one signs out before the second tab has left: it still leaves', async () => {
    const a = openTab();
    const b = openTab();
    const release = server.holdNext('password');
    const slow = b.signIn('b@test.local', 'right');
    await asked('password');
    await a.signIn('a@test.local', 'right');
    const releaseOut = server.holdNext('logout');
    release();
    await asked('logout');
    const out = a.signOut();
    releaseOut();
    await Promise.all([slow, out]);
    assert.deepEqual(b.left, [{ why: 'new_sign_in', adding: false }]);
    assert.equal(stored.size, 0);
    assert.deepEqual(server.openSessions(), []);
  });

  it('a stored sign-in that is too old does not stop a new one', async () => {
    const page = openTab();
    await signedInTab('a');
    pass(31 * MINUTE);
    assert.deepEqual(await page.signIn('b@test.local', 'right'), { kind: 'signed_in' });
    assert.deepEqual(entryKeys(), [ENTRY + stored.get(CURRENT)]);
    assert.equal(await show(page), 'visits of b');
  });

  it('a tab on the sign-in page notices that somebody signed in', async () => {
    const waiting = openTab();
    await signedInTab();
    assert.equal(waiting.check(), false);
    assert.deepEqual(waiting.left, [{ why: 'new_sign_in', adding: false }]);
  });
});

describe('signing out', () => {
  it('in this order: blank, delete, tell the server, leave', async () => {
    const tab = await signedInTab();
    tab.events.length = 0;
    await tab.signOut();
    assert.deepEqual(
      tab.events.filter((event, i, all) => event !== all[i - 1]),
      ['blank', 'delete', 'tell the server', 'leave'],
    );
    assert.deepEqual(tab.left, [{ why: 'signed_out', adding: false }]);
  });

  it('ends only this session: the phone stays signed in', async () => {
    server.signInOnPhone('a');
    const tab = await signedInTab();
    assert.deepEqual(server.openSessions(), ['a', 'a']);
    await tab.signOut();
    assert.deepEqual(server.openSessions(), ['a']);
    assert.equal(server.requests.at(-1), 'POST /auth/v1/logout?scope=local');
  });

  it('without a network: empty at once, and nobody waits longer than the limit', async () => {
    for (const how of ['never', 'offline'] as const) {
      const tab = await signedInTab();
      server.answerNext('logout', how);
      const start = performance.now();
      const out = tab.signOut();
      assert.equal(stored.size, 0);
      assert.ok(tab.events.includes('blank'));
      await out;
      assert.ok(performance.now() - start < LIMITS.signOut * 10);
      assert.equal(tab.left.length, 1);
    }
  });

  it('while another tab has a call running: its answer is not shown', async () => {
    const a = await signedInTab();
    const b = openTab();
    const release = server.holdNext('rpc');
    const showing = show(b);
    await asked('rpc');
    await a.signOut();
    release();
    assert.equal(await showing, 'not shown');
    assert.deepEqual(b.left, [{ why: 'ended', adding: false }]);
  });

  it('while a visit is being added, here or in another tab: the sign-in page is told', async () => {
    const a = await signedInTab();
    const b = openTab();
    let finish = () => {};
    const sending = () => new Promise<void>((resolve) => (finish = resolve));

    const adding = b.whileAdding(sending);
    await a.signOut();
    assert.equal(b.check(), false);
    assert.deepEqual(a.left, [{ why: 'signed_out', adding: false }]);
    assert.deepEqual(b.left, [{ why: 'ended', adding: true }]);
    finish();
    await adding;

    // The visit is finished while the server is being told.
    const c = await signedInTab();
    const last = c.whileAdding(sending);
    const release = server.holdNext('logout');
    const out = c.signOut();
    finish();
    await last;
    release();
    await out;
    assert.deepEqual(c.left, [{ why: 'signed_out', adding: true }]);
  });

  it('pressed twice: once', async () => {
    const tab = await signedInTab();
    await Promise.all([tab.signOut(), tab.signOut()]);
    assert.equal(server.count('logout'), 1);
    assert.equal(tab.left.length, 1);
  });

  it('when the server says this person may not go on', async () => {
    const tab = await signedInTab();
    await tab.turnAway('not_for_carers');
    assert.deepEqual(tab.left, [{ why: 'not_for_carers', adding: false }]);
    assert.equal(stored.size, 0);
  });
});

describe('an old tab after a new sign-in', () => {
  for (const who of ['b', 'a']) {
    it(who === 'a' ? 'the same person again' : 'another person', async () => {
      const old = await signedInTab('a');
      const other = openTab();
      await other.signOut();
      const fresh = await signedInTab(who);
      const before = new Map(stored);

      // The first thing it does when it wakes is to clear itself.
      old.events.length = 0;
      old.activity();
      assert.equal(old.events[0], 'blank');
      assert.deepEqual(old.left, [{ why: 'ended', adding: false }]);
      assert.equal(await show(old), 'sign_in_ended');
      await old.signOut();
      assert.deepEqual(stored, before, 'the old tab changed the new sign-in');
      assert.equal(await show(fresh), `visits of ${who}`);
    });
  }

  it('its click does not make the new 30 minutes longer', async () => {
    const old = await signedInTab('a');
    await openTab().signOut();
    const fresh = await signedInTab('b');
    pass(20 * MINUTE);
    old.activity();
    pass(10 * MINUTE);
    assert.equal(fresh.watch(), 'over');
  });
});

describe('one 30 minutes for all tabs', () => {
  it('a hidden tab ends nothing while another one is used', async () => {
    const used = await signedInTab();
    const hidden = openTab({ hidden: true });
    pass(29 * MINUTE);
    used.activity();
    pass(10 * MINUTE);
    assert.equal(hidden.watch(), 'active');
    pass(19 * MINUTE);
    assert.equal(hidden.watch(), 'warn');
    pass(MINUTE);
    assert.equal(hidden.watch(), 'over');
    assert.equal(stored.size, 0);
    assert.equal(used.check(), false);
    await wait(LIMITS.signOut);
    assert.deepEqual(hidden.left, [{ why: 'idle', adding: false }]);
  });

  it('a click after the limit rescues nothing', async () => {
    const tab = await signedInTab();
    pass(30 * MINUTE);
    tab.activity();
    assert.equal(stored.size, 0);
    assert.equal(tab.signedIn(), false);
  });

  it('writes the activity at most once a second', async () => {
    let writes = 0;
    await signedInTab();
    const tab = openTab({
      store: {
        set: (key, value) => {
          writes += 1;
          stored.set(key, value);
        },
      },
    });
    for (let i = 0; i < 30; i += 1) {
      pass(100);
      tab.activity();
    }
    assert.equal(writes, 3);
  });

  it('a call after the limit is not sent', async () => {
    const tab = await signedInTab();
    pass(31 * MINUTE);
    assert.equal(await show(tab), 'sign_in_ended');
    assert.equal(server.count('rpc'), 0);
  });
});

describe('coming back to a tab', () => {
  // The browser's side of one tab. done: what happened to the page, in order.
  function browserOf(tab: Tab) {
    const done: string[] = [];
    const body = {
      set hidden(on: boolean) {
        done.push(on ? 'hidden' : 'shown');
      },
    };
    const page = Object.assign(new EventTarget(), { hidden: false, body });
    const view = Object.assign(new EventTarget(), {
      location: { reload: () => void done.push('loaded again') },
    });
    watchTab(tab, view, page);
    // Signing in has left its own events.
    tab.events.length = 0;
    const look = (hidden: boolean) => {
      page.hidden = hidden;
      page.dispatchEvent(new Event('visibilitychange'));
    };
    const back = (persisted: boolean) =>
      view.dispatchEvent(Object.assign(new Event('pageshow'), { persisted }));
    return { done, look, back, storage: () => view.dispatchEvent(new Event('storage')) };
  }

  it('looked at again after the limit: over in the same moment', async () => {
    const tab = await signedInTab();
    const { look } = browserOf(tab);
    look(true);
    pass(30 * MINUTE);
    assert.deepEqual(tab.events, []);
    // Nothing is waited for between here and the checks.
    look(false);
    assert.equal(tab.events[0], 'blank');
    assert.equal(tab.signedIn(), false);
    assert.equal(stored.size, 0);
    await wait(LIMITS.signOut);
    assert.deepEqual(tab.left, [{ why: 'idle', adding: false }]);
  });

  it('becoming hidden does nothing, also after the limit', async () => {
    const tab = await signedInTab();
    const { look } = browserOf(tab);
    pass(30 * MINUTE);
    look(true);
    assert.deepEqual(tab.events, []);
    assert.equal(tab.signedIn(), true);
  });

  it('a frozen page that comes back: hidden first, then loaded again', async () => {
    const { done, back } = browserOf(await signedInTab());
    back(false);
    assert.deepEqual(done, []);
    back(true);
    assert.deepEqual(done, ['hidden', 'loaded again']);
  });

  it('another tab signed out: blank as soon as the store says so', async () => {
    const tab = await signedInTab();
    const { storage } = browserOf(tab);
    storage();
    assert.deepEqual(tab.events, []);
    await openTab().signOut();
    storage();
    assert.equal(tab.events[0], 'blank');
    assert.deepEqual(tab.left, [{ why: 'ended', adding: false }]);
  });
});

describe('a hidden tab', () => {
  it('makes no call until it is looked at', async () => {
    await signedInTab();
    const tab = openTab({ hidden: true });
    const showing = show(tab);
    await wait(20);
    assert.equal(server.count('rpc'), 0);
    tab.look();
    assert.equal(await showing, 'visits of a');
  });

  it('looked at after a sign-out: no call', async () => {
    const other = await signedInTab();
    const tab = openTab({ hidden: true });
    const showing = show(tab);
    await other.signOut();
    tab.look();
    assert.equal(await showing, 'sign_in_ended');
    assert.equal(server.count('rpc'), 0);
  });
});

describe('no leftovers', () => {
  const leave = (name: string) => {
    stored.set(ENTRY + name, '{}');
    stored.set(LAST + name, String(START));
  };

  it('are deleted when a page opens and at a sign-in; other keys stay', async () => {
    stored.set('something-else', 'x');
    leave('old');
    openTab();
    await lockFree();
    assert.deepEqual([...stored.keys()], ['something-else']);

    const tab = openTab();
    await lockFree();
    leave('old');
    await tab.signIn('a@test.local', 'right');
    assert.deepEqual(entryKeys(), [`${ENTRY}name-1`]);
    openTab();
    await lockFree();
    assert.equal(stored.size, 4);
  });

  it('a page that opens while another stores a new sign-in does not delete it', async () => {
    let other: Tab | undefined;
    const tab = openTab({
      store: {
        set: (key, value) => {
          // After the sign-in is stored, before its name is.
          if (key === CURRENT) other = openTab();
          stored.set(key, value);
        },
      },
    });
    assert.deepEqual(await tab.signIn('a@test.local', 'right'), { kind: 'signed_in' });
    await lockFree();
    assert.ok(other);
    assert.equal(await show(tab), 'visits of a');
  });
});
