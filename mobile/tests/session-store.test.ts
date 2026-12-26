// Tests for src/lib/session-store.ts (Task 14b): saving, reading and removing
// the session, and signing out, with a fake secure store that can fail, hang
// or die at any call. Run with: npm test
// The clock is run by hand, so the time limits take no time. Fake data only.

import assert from 'node:assert/strict';
import { describe, test, type TestContext } from 'node:test';

import { createClient } from '@supabase/supabase-js';

import { createSessionStore, type SecureStore, sessionStoreKey } from '../src/lib/session-store.ts';

const NOW = Date.parse('2026-12-26T10:00:00Z');
const URL_ = 'https://project.supabase.test';
const KEY = 'sb-project-auth-token';
const PIECE = 1_800;

// A stored session of about `pieces` pieces.
function sessionText(user: string, pieces = 2, secondsLeft = 3_600): string {
  return JSON.stringify({
    access_token: `access-${user}-`.padEnd((pieces - 1) * PIECE + 300, user.slice(-1)),
    refresh_token: `refresh-${user}`,
    token_type: 'bearer',
    expires_in: 3600,
    expires_at: NOW / 1000 + secondsLeft,
    user: { id: user },
  });
}

type Op = 'get' | 'set' | 'delete';

// A phone's secure store. `before` runs before every call and can throw or
// wait; a call that throws there has changed nothing.
class FakePhone {
  values = new Map<string, string>();
  calls: string[] = [];
  before: (op: Op, key: string) => void | Promise<void> = () => {};

  private async call<T>(op: Op, key: string, work: () => T): Promise<T> {
    this.calls.push(`${op} ${key}`);
    await this.before(op, key);
    return work();
  }
  secureStore: SecureStore = {
    getItemAsync: (key) => this.call('get', key, () => this.values.get(key) ?? null),
    setItemAsync: (key, value) => this.call('set', key, () => void this.values.set(key, value)),
    deleteItemAsync: (key) => this.call('delete', key, () => void this.values.delete(key)),
  };
  // The app as it starts: nothing remembered but what is stored.
  open = () => createSessionStore(this.secureStore, KEY);

  // As the app stored it before Task 14b.
  putOldFormat(text: string): void {
    const count = Math.ceil(text.length / PIECE);
    for (let i = 0; i < count; i++) {
      this.values.set(`${KEY}.${i}`, text.slice(i * PIECE, (i + 1) * PIECE));
    }
    this.values.set(`${KEY}.count`, String(count));
  }
}

// A phone with a stored session, in each of the three forms.
async function phoneWith(form: 'old' | 'a' | 'b', text: string): Promise<FakePhone> {
  const phone = new FakePhone();
  if (form === 'old') phone.putOldFormat(text);
  else {
    await phone.open().storage.setItem(KEY, text);
    if (form === 'b') await phone.open().storage.setItem(KEY, text);
  }
  phone.calls = [];
  return phone;
}
const FORMS = ['old', 'a', 'b'] as const;

const dieAfter = (phone: FakePhone, calls: number) => {
  let left = calls;
  phone.before = () => {
    if (left-- <= 0) throw new Error('the phone is off');
  };
};
const hang = () => new Promise<void>(() => {});

const fakeClock = (t: TestContext) =>
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'], now: NOW });

async function settle(): Promise<void> {
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setImmediate(resolve));
}

// Runs the clock until the work is done; returns its value and the seconds.
async function run<T>(t: TestContext, work: Promise<T>, limit = 60) {
  let done = false;
  work.then(
    () => (done = true),
    () => (done = true),
  );
  let tenths = 0;
  await settle();
  while (!done && tenths < limit * 10) {
    t.mock.timers.tick(100);
    tenths++;
    await settle();
  }
  assert.ok(done, `not finished after ${limit} seconds`);
  return { value: await work, seconds: tenths / 10 };
}

describe('the name of the session', () => {
  for (const url of [
    'https://abcdefgh.supabase.co',
    'https://abcdefgh.supabase.co/',
    ' https://ABCDEFGH.supabase.co ',
    'http://127.0.0.1:54321',
    'http://localhost:54321',
    'https://auth.agency.test/path',
  ]) {
    test(`${url.trim()}: the same as the library's own`, async () => {
      const asked = new Set<string>();
      const supabase = createClient(url, 'sb_publishable_fake', {
        auth: {
          storage: {
            getItem: async (key) => (asked.add(key), null),
            setItem: async () => {},
            removeItem: async () => {},
          },
          autoRefreshToken: false,
          detectSessionInUrl: false,
        },
      });
      await supabase.auth.getSession();
      assert.deepEqual([...asked], [sessionStoreKey(url)]);
    });
  }
});

describe('saving', () => {
  test('what is saved is read back, in pieces of at most 1,800', async () => {
    const phone = new FakePhone();
    const text = sessionText('user-a', 3);
    await phone.open().storage.setItem(KEY, text);
    assert.equal(await phone.open().storage.getItem(KEY), text);
    assert.deepEqual(await phone.open().read(), {
      kind: 'found',
      userId: 'user-a',
      expiresAt: NOW + 3_600_000,
    });
    assert.ok([...phone.values.values()].every((value) => value.length <= PIECE));
    // The secure store accepts only these characters in a name.
    assert.ok([...phone.values.keys()].every((key) => /^[\w.-]+$/.test(key)));
  });

  for (const form of FORMS) {
    for (const [from, to] of [
      [2, 2],
      [3, 2],
      [2, 3],
    ]) {
      test(`killed at any step (form ${form}, ${from} to ${to} pieces): old or new, whole`, async () => {
        const before = sessionText('user-old', from);
        const after = sessionText('user-new', to);
        const seen = new Set<string>();
        let finished = false;
        for (let step = 0; !finished; step++) {
          assert.ok(step < 200);
          const phone = await phoneWith(form, before);
          dieAfter(phone, step);
          await phone.open().storage.setItem(KEY, after).catch(() => {});
          finished = phone.calls.length <= step;
          phone.before = () => {};
          const now = await phone.open().storage.getItem(KEY);
          assert.ok(now === before || now === after, `mixed after step ${step}`);
          assert.equal((await phone.open().read()).kind, 'found');
          seen.add(now === before ? 'old' : 'new');
          // The next save works, and leaves nothing else behind.
          const next = sessionText('user-next', 2);
          await phone.open().storage.setItem(KEY, next);
          assert.equal(await phone.open().storage.getItem(KEY), next);
          assert.equal(phone.values.size, 3, `left behind after step ${step}`);
        }
        assert.deepEqual([...seen], ['old', 'new']);
      });
    }
  }

  test('a value that is far too large is refused, and the old one stays', async () => {
    const text = sessionText('user-a');
    const phone = await phoneWith('a', text);
    await assert.rejects(phone.open().storage.setItem(KEY, 'x'.repeat(PIECE * 10 + 1)));
    assert.equal(await phone.open().storage.getItem(KEY), text);
  });

  test('one at a time: two saves and a read never mix', async () => {
    const phone = new FakePhone();
    phone.before = () => new Promise((resolve) => setImmediate(resolve));
    const store = phone.open();
    const [first, second] = [sessionText('user-1', 3), sessionText('user-2', 2)];
    const work = [
      store.storage.setItem(KEY, first),
      store.storage.getItem(KEY),
      store.storage.setItem(KEY, second),
      store.storage.getItem(KEY),
    ];
    assert.deepEqual(await Promise.all(work), [undefined, first, undefined, second]);
    assert.equal(phone.values.size, 3);
  });
});

describe('reading', () => {
  test("today's format is still read, and replaced at the next save", async () => {
    const text = sessionText('user-a', 3);
    const phone = await phoneWith('old', text);
    assert.equal(await phone.open().storage.getItem(KEY), text);
    assert.equal((await phone.open().read()).kind, 'found');
    await phone.open().storage.setItem(KEY, text);
    assert.equal(phone.values.get(`${KEY}.count`), 'a:3');
    assert.equal(phone.values.has(`${KEY}.0`), false);
  });

  test('nothing stored', async () => {
    assert.deepEqual(await new FakePhone().open().read(), { kind: 'none' });
    assert.equal(await new FakePhone().open().storage.getItem(KEY), null);
  });

  test('a missing piece: unreadable for us, null for the library', async () => {
    for (const form of FORMS) {
      const phone = await phoneWith(form, sessionText('user-a', 2));
      phone.values.delete([...phone.values.keys()].find((key) => key.endsWith('.1')) ?? '');
      assert.deepEqual(await phone.open().read(), { kind: 'unreadable' });
      assert.equal(await phone.open().storage.getItem(KEY), null);
    }
  });

  test('a count that is not a valid number: unreadable, not "none"', async () => {
    for (const count of ['', 'abc', '0', '-1', '2x', '1.5', 'c:2', 'a:', 'a:0', 'a:99', 'NaN']) {
      const phone = await phoneWith('a', sessionText('user-a'));
      phone.values.set(`${KEY}.count`, count);
      assert.deepEqual(await phone.open().read(), { kind: 'unreadable' }, count);
      assert.equal(await phone.open().storage.getItem(KEY), null);
    }
  });

  test('a store that fails or does not answer: unreadable, within 5 seconds', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a'));
    phone.before = () => {
      throw new Error('store failed');
    };
    assert.deepEqual(await phone.open().read(), { kind: 'unreadable' });
    phone.before = hang;
    const { value, seconds } = await run(t, phone.open().read());
    assert.deepEqual(value, { kind: 'unreadable' });
    assert.equal(seconds, 5);
  });
});

// The real library on this phone. answer: the network, for the logout request.
function realLibrary(
  store: ReturnType<FakePhone['open']>,
  answer: (url: string) => Response | Promise<Response>,
) {
  const requests: string[] = [];
  const events: string[] = [];
  const supabase = createClient(URL_, 'sb_publishable_fake', {
    auth: { storage: store.storage, autoRefreshToken: false, detectSessionInUrl: false },
    global: {
      fetch: async (input) => {
        requests.push(String(input));
        return answer(String(input));
      },
    },
  });
  supabase.auth.onAuthStateChange((event) => void events.push(event));
  return { supabase, requests, events, signOut: () => supabase.auth.signOut({ scope: 'local' }) };
}
const loggedOut = () => new Response(null, { status: 204 });
const noNetwork = (): Response => {
  throw new TypeError('Network request failed');
};

describe('an incomplete session and the real library', () => {
  for (const missing of ['access_token', 'expires_at']) {
    test(`no ${missing}: kept, no SIGNED_OUT, and unreadable`, async (t) => {
      fakeClock(t);
      const text = JSON.stringify({ ...JSON.parse(sessionText('user-a')), [missing]: undefined });
      const phone = await phoneWith('a', text);
      const before = new Map(phone.values);
      const store = phone.open();
      const { supabase, requests, events } = realLibrary(store, noNetwork);
      const { value } = await run(t, supabase.auth.getSession());
      await settle();
      assert.equal(value.data.session, null);
      assert.deepEqual(events, ['INITIAL_SESSION']);
      assert.deepEqual(requests, []);
      assert.deepEqual(phone.values, before);
      assert.deepEqual(await store.read(), { kind: 'unreadable' });
    });
  }
});

describe('signing out', () => {
  test('token still valid: online and offline, the library does it and nothing is left', async (t) => {
    fakeClock(t);
    for (const network of [loggedOut, noNetwork]) {
      for (const form of FORMS) {
        const phone = await phoneWith(form, sessionText('user-a'));
        const store = phone.open();
        const library = realLibrary(store, network);
        const { value, seconds } = await run(t, store.signOut(library.signOut));
        assert.equal(value, true);
        assert.equal(seconds, 0);
        assert.equal(phone.values.size, 0);
        assert.ok(library.events.includes('SIGNED_OUT'));
        assert.equal(library.requests.length, 1);
      }
    }
  });

  test('token expired, or session unreadable: removed before the library is called', async (t) => {
    fakeClock(t);
    for (const text of [sessionText('user-a', 2, -10), sessionText('user-a', 2, 60), '{}']) {
      const phone = await phoneWith('a', text);
      const store = phone.open();
      let sizeAtCall = -1;
      const { value } = await run(
        t,
        store.signOut(async () => void (sizeAtCall = phone.values.size)),
      );
      assert.equal(value, true);
      assert.equal(sizeAtCall, 0);
    }
  });

  test('token expired, offline, the real library: at once, and it says SIGNED_OUT', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    const store = phone.open();
    const { supabase, requests, events } = realLibrary(store, noNetwork);
    const sinceEvents = events.length;
    const { value, seconds } = await run(
      t,
      store.signOut(() => supabase.auth.signOut({ scope: 'local' })),
    );
    assert.equal(value, true);
    assert.equal(seconds, 0);
    assert.ok(events.slice(sinceEvents).includes('SIGNED_OUT'));
    assert.ok(requests.every((url) => !url.includes('logout')));
    assert.equal(phone.values.size, 0);
  });

  test('a removal that fails, at each name: reported, the library not called; a retry removes everything', async (t) => {
    fakeClock(t);
    for (const form of FORMS) {
      const names = [...(await phoneWith(form, sessionText('user-a', 3, -10))).values.keys()];
      assert.equal(names.length, 4);
      for (const failing of names) {
        const phone = await phoneWith(form, sessionText('user-a', 3, -10));
        const store = phone.open();
        phone.before = (op, key) => {
          if (op === 'delete' && key === failing) throw new Error('store failed');
        };
        let called = 0;
        const library = async () => void called++;
        assert.equal(await store.signOut(library), false, failing);
        assert.equal(called, 0);
        assert.deepEqual([...phone.values.keys()].includes(failing), true);
        // While the count is there, the session is still whole.
        if (failing.endsWith('.count')) assert.equal((await store.read()).kind, 'found');
        phone.before = () => {};
        assert.equal(await store.signOut(library), true);
        assert.equal(called, 1);
        assert.equal(phone.values.size, 0);
      }
    }
  });

  test('a store that forgets to delete is noticed', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    phone.secureStore.deleteItemAsync = async () => {};
    assert.equal(await phone.open().signOut(async () => {}), false);
  });

  test('killed at any step of a removal: whole, or not signed in; then a retry leaves nothing', async (t) => {
    fakeClock(t);
    let finished = false;
    for (let step = 0; !finished; step++) {
      assert.ok(step < 300);
      const phone = await phoneWith('b', sessionText('user-a', 3, -10));
      dieAfter(phone, step);
      await phone.open().signOut(async () => {});
      finished = phone.calls.length <= step;
      phone.before = () => {};
      assert.ok(['found', 'none'].includes((await phone.open().read()).kind));
      assert.equal(await phone.open().signOut(async () => {}), true);
      assert.equal(phone.values.size, 0);
    }
  });

  test('a renewal that saves late: the session is removed again', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    const store = phone.open();
    const gone = await store.signOut(() => store.storage.setItem(KEY, sessionText('user-a', 3)));
    assert.equal(gone, true);
    assert.equal(phone.values.size, 0);
  });

  test('a library that fails does not stop it', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a'));
    assert.equal(await phone.open().signOut(() => Promise.reject(new Error('x'))), true);
    assert.equal(phone.values.size, 0);
  });

  test('two taps: one sign-out, one answer', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    const store = phone.open();
    let called = 0;
    const library = async () => void called++;
    assert.deepEqual(await Promise.all([store.signOut(library), store.signOut(library)]), [true, true]);
    assert.equal(called, 1);
  });
});

describe('signing out and the next sign-in', () => {
  const signedIn = (user: string) => JSON.parse(sessionText(user));

  for (const next of ['user-b', 'user-a']) {
    test(`a slow logout request does not remove the next session (${next})`, async (t) => {
      fakeClock(t);
      const phone = await phoneWith('a', sessionText('user-a'));
      const store = phone.open();
      let answerLogout = (_: Response) => {};
      const library = realLibrary(store, (url) =>
        url.includes('/logout')
          ? new Promise((resolve) => (answerLogout = resolve))
          : new Response(JSON.stringify({ ...signedIn(next), refresh_token: 'refresh-next' })),
      );
      const signingOut = store.signOut(library.signOut);
      await settle();
      // The sign-in screen can already be open.
      assert.ok(library.events.includes('SIGNED_OUT'));
      const signingIn = (async () => {
        await store.signOutFinished();
        return library.supabase.auth.signInWithPassword({ email: 'b@test.local', password: 'fake' });
      })();
      const { value, seconds } = await run(t, signingIn);
      assert.equal(value.error, null);
      assert.ok(seconds <= 10, `waited ${seconds}`);
      assert.equal(await signingOut, true);
      answerLogout(loggedOut());
      await settle();
      const stored = JSON.parse((await store.storage.getItem(KEY)) ?? 'null');
      assert.equal(stored?.refresh_token, 'refresh-next');
    });
  }

  test('a late removal by an old sign-out does not touch a newer sign-in', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    const store = phone.open();
    let removeLate = () => {};
    const oldSignOut = () =>
      new Promise<void>((resolve, reject) => {
        removeLate = () => void store.storage.removeItem(KEY).then(resolve, reject);
      });
    assert.equal((await run(t, store.signOut(oldSignOut))).value, true);
    await store.signOutFinished();
    const next = sessionText('user-b');
    await store.storage.setItem(KEY, next);
    removeLate();
    await settle();
    assert.equal(await store.storage.getItem(KEY), next);
  });

  test('a refused renewal still removes its expired session', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    await phone.open().storage.removeItem(KEY);
    assert.equal(phone.values.size, 0);
  });

  test('a removal the library asks for and that fails is an error', async (t) => {
    fakeClock(t);
    const phone = await phoneWith('a', sessionText('user-a', 2, -10));
    phone.before = (op) => {
      if (op === 'delete') throw new Error('store failed');
    };
    await assert.rejects(phone.open().storage.removeItem(KEY));
  });

  for (const hanging of ['get', 'delete'] as const) {
    test(`a store that hangs (${hanging}): over in 10 seconds, and no late step`, async (t) => {
      fakeClock(t);
      const phone = await phoneWith('a', sessionText('user-a', 2, -10));
      const store = phone.open();
      let wake = () => {};
      let hung = false;
      phone.before = (op) => {
        if (op !== hanging || hung) return;
        hung = true;
        return new Promise<void>((resolve) => (wake = resolve));
      };
      let called = 0;
      const { value, seconds } = await run(t, store.signOut(async () => void called++));
      assert.equal(value, false);
      assert.equal(seconds, 10);
      await store.signOutFinished();
      // The next sign-in saves; then the old call comes back to life.
      const next = sessionText('user-b');
      const saving = store.storage.setItem(KEY, next);
      const callsBefore = phone.calls.length;
      wake();
      await run(t, saving);
      assert.equal(called, 0);
      assert.equal(await store.storage.getItem(KEY), next);
      // The first call after waking belongs to the new save.
      assert.ok(!phone.calls.slice(callsBefore, callsBefore + 1).some((c) => c.startsWith('delete')));
    });
  }
});
