// Tests for src/lib/renewal-filter.ts (Task 14b): the real Supabase library
// with the filter, a fake network and a fake store. Run with: npm test
// The clock is run by hand, so the long waits take no time. Fake data only.

import assert from 'node:assert/strict';
import { describe, test, type TestContext } from 'node:test';

import { createClient } from '@supabase/supabase-js';

import { createRenewalFilter, type RenewalResult } from '../src/lib/renewal-filter.ts';

const NOW = Date.parse('2026-12-26T10:00:00Z');
const KEY = 'sb-project-auth-token';
const EXPIRED = NOW / 1000 - 3600;

const session = (changes: object = {}) => ({
  access_token: 'SECRET-access',
  refresh_token: 'SECRET-refresh',
  token_type: 'bearer',
  expires_in: 3600,
  expires_at: EXPIRED,
  user: { id: 'user-a' },
  ...changes,
});
const renewed = () =>
  session({ access_token: 'SECRET-access-2', refresh_token: 'SECRET-refresh-2', expires_at: NOW / 1000 + 3600 });

const json = (status: number, body: object, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...headers },
  });
const wifiPage = (status: number) => new Response('<html>Hotel Wi-Fi</html>', { status });
const noNetwork = (): Response => {
  throw new TypeError('Network request failed: SECRET-refresh');
};

type Call = { url: string; init?: RequestInit };

// A signed-in phone whose token has expired. answer: what the network does.
function phone(
  t: TestContext,
  answer: (call: Call) => Response | Promise<Response>,
  stored: object | null = session(),
) {
  t.mock.timers.enable({ apis: ['setTimeout', 'setInterval', 'Date'], now: NOW });
  const logged: unknown[] = [];
  for (const method of ['log', 'info', 'warn', 'error', 'debug'] as const) {
    t.mock.method(console, method, (...args: unknown[]) => void logged.push(...args));
  }
  const store = new Map<string, string>(stored ? [[KEY, JSON.stringify(stored)]] : []);
  const raw = store.get(KEY);
  const calls: Call[] = [];
  const results: RenewalResult[] = [];
  const filter = createRenewalFilter(
    async (input, init) => {
      const call = { url: String(input), init };
      calls.push(call);
      return answer(call);
    },
    (result) => results.push(result),
  );
  const supabase = createClient('https://project.supabase.test', 'sb_publishable_fake', {
    auth: {
      storage: {
        getItem: async (key: string) => store.get(key) ?? null,
        setItem: async (key: string, value: string) => void store.set(key, value),
        removeItem: async (key: string) => void store.delete(key),
      },
      // The app starts renewing by itself, once the server answers.
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
    global: { fetch: filter.fetch },
  });
  return {
    supabase,
    filter,
    results,
    logged,
    calls,
    renewals: () => calls.filter((call) => call.url.includes('grant_type=refresh_token')).length,
    stored: () => store.get(KEY),
    kept: () => store.get(KEY) === raw,
  };
}

// Lets the promises that are ready run, without moving the clock.
async function settle(): Promise<void> {
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setImmediate(resolve));
}

// Runs the clock until the work is done. Returns its value and the seconds it
// took on that clock.
async function run<T>(t: TestContext, work: Promise<T>, limit = 120) {
  let done = false;
  work.then(
    () => (done = true),
    () => (done = true),
  );
  let seconds = 0;
  await settle();
  while (!done && seconds < limit) {
    t.mock.timers.tick(100);
    seconds += 0.1;
    await settle();
  }
  assert.ok(done, `not finished after ${limit} seconds`);
  return { value: await work, seconds };
}

describe('only the renewal is touched', () => {
  test('a wrong password reaches the library unchanged', async (t) => {
    const error = { code: 'invalid_credentials', message: 'Invalid login credentials' };
    const p = phone(t, () => json(400, error, { 'X-Supabase-Api-Version': '2024-01-01' }), null);
    const { value } = await run(
      t,
      p.supabase.auth.signInWithPassword({ email: 'carer@test.local', password: 'fake' }),
    );
    assert.equal(value.error?.code, 'invalid_credentials');
    assert.equal(value.error?.status, 400);
    assert.deepEqual(p.results, []);
  });

  test('too many sign-ins (429) and a Wi-Fi page are not hidden at sign-in', async (t) => {
    let answer = () => json(429, { code: 429, error_code: 'over_request_rate_limit', msg: 'x' });
    const p = phone(t, () => answer(), null);
    const signIn = () =>
      run(t, p.supabase.auth.signInWithPassword({ email: 'carer@test.local', password: 'fake' }));
    assert.equal((await signIn()).value.error?.status, 429);
    answer = () => wifiPage(403);
    assert.equal((await signIn()).value.error?.name, 'AuthUnknownError');
    assert.deepEqual(p.results, []);
  });

  test('other requests: the same arguments, the same answer, the same error', async () => {
    const reply = new Response('x');
    const failure = new Error('their own error');
    const seen: unknown[] = [];
    let fail = false;
    const { fetch } = createRenewalFilter(
      async (input, init) => {
        seen.push(input, init);
        if (fail) throw failure;
        return reply;
      },
      () => assert.fail('not a renewal'),
    );
    const init = { method: 'POST' };
    for (const url of [
      'https://project.supabase.test/auth/v1/token?grant_type=password',
      'https://project.supabase.test/auth/v1/logout?scope=local',
      'https://project.supabase.test/rest/v1/rpc/submit_visit_note',
      'https://project.supabase.test/rest/v1/notes?text=grant_type=refresh_token',
    ]) {
      fail = false;
      assert.equal(await fetch(url, init), reply);
      assert.equal(seen.at(-2), url);
      assert.equal(seen.at(-1), init);
      fail = true;
      await assert.rejects(fetch(url, init), (error) => error === failure);
    }
  });

  test('sign-out with a valid token is sent as usual', async (t) => {
    const p = phone(t, () => new Response(null, { status: 204 }), renewed());
    const { value } = await run(t, p.supabase.auth.signOut({ scope: 'local' }));
    assert.equal(value.error, null);
    assert.ok(p.calls[0].url.endsWith('/logout?scope=local'));
    assert.equal(p.stored(), undefined);
  });
});

describe('a clear answer reaches the library', () => {
  test('a good renewal: the new session is stored', async (t) => {
    const p = phone(t, () => json(200, renewed()));
    const { value } = await run(t, p.supabase.auth.getSession());
    assert.equal(value.data.session?.access_token, 'SECRET-access-2');
    assert.equal(JSON.parse(p.stored() ?? '').refresh_token, 'SECRET-refresh-2');
    assert.deepEqual(p.results, [{ kind: 'renewed' }]);
  });

  for (const [name, body, headers] of [
    ['new', { code: 'refresh_token_not_found', message: 'x' }, { 'X-Supabase-Api-Version': '2024-01-01' }],
    ['old', { code: 400, error_code: 'refresh_token_not_found', msg: 'x' }, {}],
  ] as const) {
    test(`a clear refusal, ${name} error shape: the session is removed`, async (t) => {
      const p = phone(t, () => json(400, body, headers));
      const events: string[] = [];
      p.supabase.auth.onAuthStateChange((event) => void events.push(event));
      await run(t, p.supabase.auth.getSession());
      assert.equal(p.stored(), undefined);
      assert.ok(events.includes('SIGNED_OUT'));
      assert.deepEqual(p.results, [{ kind: 'refused', code: 'refresh_token_not_found' }]);
    });
  }

  test('the copy has the same status, headers and body', async () => {
    const body = { code: 400, error_code: 'user_banned', msg: 'x' };
    const { fetch } = createRenewalFilter(
      async () => json(400, body, { 'X-Test': 'yes' }),
      () => {},
    );
    const copy = await fetch('https://project.supabase.test/auth/v1/token?grant_type=refresh_token');
    assert.equal(copy.status, 400);
    assert.equal(copy.ok, false);
    assert.equal(copy.headers.get('X-Test'), 'yes');
    assert.deepEqual(await copy.json(), body);
  });
});

describe('anything unclear keeps the session', () => {
  for (const [name, answer, status, code] of [
    ['429', () => json(429, { code: 429, error_code: 'over_request_rate_limit' }), 429, 'over_request_rate_limit'],
    ['500', () => json(500, { code: 500, error_code: 'unexpected_failure' }), 500, 'unexpected_failure'],
    ['503', () => json(503, { message: 'down' }), 503, null],
    ['an unknown 401', () => json(401, { message: 'Invalid API key' }), 401, null],
    ['a Wi-Fi page with 200', () => wifiPage(200), 200, null],
    ['a Wi-Fi page with 403', () => wifiPage(403), 403, null],
    ['a Wi-Fi page with 511', () => wifiPage(511), 511, null],
  ] as const) {
    test(`${name}: kept, sent once, counted once`, async (t) => {
      const p = phone(t, answer);
      const events: string[] = [];
      p.supabase.auth.onAuthStateChange((event) => void events.push(event));
      const { value } = await run(t, p.supabase.auth.getSession());
      assert.equal(value.data.session, null);
      assert.equal(value.error?.name, 'AuthRetryableFetchError');
      assert.ok(p.kept());
      assert.ok(!events.includes('SIGNED_OUT'));
      assert.equal(p.renewals(), 1);
      assert.deepEqual(p.results, [{ kind: 'unclear', code, status }]);
    });
  }

  test('no network: kept', async (t) => {
    const p = phone(t, noNetwork);
    await run(t, p.supabase.auth.getSession());
    assert.ok(p.kept());
    assert.equal(p.results.length, p.renewals());
    assert.ok(p.results.every((result) => result.kind === 'no_answer'));
  });

  test('no answer: stopped after 15 seconds, and kept', async (t) => {
    const p = phone(t, () => new Promise<Response>(() => {}));
    const pending = p.supabase.auth.getSession();
    await settle();
    t.mock.timers.tick(14_999);
    await settle();
    assert.equal(p.results.length, 0);
    t.mock.timers.tick(1);
    await settle();
    assert.deepEqual(p.results, [{ kind: 'no_answer' }]);
    assert.equal(p.calls[0].init?.signal?.aborted, true);
    await run(t, pending);
    assert.ok(p.kept());
  });

  test('an answer whose body never ends: the same limit', async (t) => {
    const p = phone(t, () => new Response(new ReadableStream({}), { status: 200 }));
    const { seconds } = await run(t, p.supabase.auth.getSession());
    assert.ok(seconds < 32, `took ${seconds}`);
    assert.ok(p.kept());
    assert.equal(p.results[0].kind, 'no_answer');
  });
});

describe('the 30-second wait', () => {
  const tooMany = () => json(429, { code: 429, error_code: 'over_request_rate_limit' });

  test('nothing is sent or counted during it; the next real try can work', async (t) => {
    let answer = tooMany;
    const p = phone(t, () => answer());
    await run(t, p.supabase.auth.getSession());
    assert.equal(p.renewals(), 1);
    assert.equal(p.results.length, 1);
    answer = () => json(200, renewed());
    // The library itself waits another 60 seconds after a failed round.
    t.mock.timers.tick(61_000);
    const { value } = await run(t, p.supabase.auth.getSession());
    assert.equal(value.data.session?.access_token, 'SECRET-access-2');
    assert.deepEqual(p.results.map((result) => result.kind), ['unclear', 'renewed']);
  });

  test('two real failures count as two', async (t) => {
    const p = phone(t, tooMany);
    await run(t, p.supabase.auth.getSession());
    t.mock.timers.tick(61_000);
    await run(t, p.supabase.auth.getSession());
    assert.equal(p.renewals(), 2);
    assert.equal(p.results.length, 2);
  });

  test('the clock moved back an hour: one wait of 30 seconds, then it is sent', async (t) => {
    // The filter alone: the library's own 60-second wait also uses the clock.
    t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: NOW });
    let sent = 0;
    const { fetch } = createRenewalFilter(
      async () => (++sent === 1 ? tooMany() : json(200, renewed())),
      () => {},
    );
    const renew = () => fetch('https://project.supabase.test/auth/v1/token?grant_type=refresh_token');
    await assert.rejects(renew());
    t.mock.timers.setTime(NOW - 3_600_000);
    const waited = renew().then(
      () => 'sent',
      () => 'waited',
    );
    const { value, seconds } = await run(t, waited);
    assert.equal(value, 'waited');
    assert.ok(seconds <= 30.1, `waited ${seconds}`);
    assert.equal(sent, 1);
    assert.equal((await renew()).status, 200);
    assert.equal(sent, 2);
  });

  // A phone in the middle of the wait.
  async function waiting(t: TestContext, other: (call: Call) => Response) {
    const p = phone(t, (call) =>
      call.url.includes('grant_type=refresh_token') ? tooMany() : other(call),
    );
    const pending = p.supabase.auth.getSession();
    await settle();
    t.mock.timers.tick(1_000);
    await settle();
    assert.equal(p.results.length, 1);
    return { ...p, pending };
  }

  test('a new sign-in does not wait for it, and stays signed in after it', async (t) => {
    const p = await waiting(t, () => json(200, renewed()));
    const signIn = await run(
      t,
      p.supabase.auth.signInWithPassword({ email: 'carer@test.local', password: 'fake' }),
    );
    assert.equal(signIn.value.error, null);
    assert.equal(signIn.seconds, 0);
    const now = await run(t, p.supabase.auth.getSession());
    assert.equal(now.value.data.session?.access_token, 'SECRET-access-2');
    assert.equal(now.seconds, 0);
    await run(t, p.pending);
    assert.equal(JSON.parse(p.stored() ?? '').access_token, 'SECRET-access-2');
  });

  test('"Sign in again" (setSession with the new session) does not wait for it', async (t) => {
    // A real token's shape: the library reads its end time. Not a real token.
    const part = (value: object) => Buffer.from(JSON.stringify(value)).toString('base64url');
    const token = `${part({ alg: 'none' })}.${part({ exp: NOW / 1000 + 3600 })}.c2ln`;
    const p = await waiting(t, () => json(200, { id: 'user-a' }));
    const { value, seconds } = await run(
      t,
      p.supabase.auth.setSession({ access_token: token, refresh_token: 'SECRET-refresh-3' }),
    );
    assert.equal(value.error, null);
    assert.equal(seconds, 0);
    await run(t, p.pending);
    assert.equal(JSON.parse(p.stored() ?? '').refresh_token, 'SECRET-refresh-3');
  });

  test('sign-out does not wait for it', async (t) => {
    const p = await waiting(t, () => new Response(null, { status: 204 }));
    const { seconds } = await run(
      t,
      p.filter.whileSigningOut(() => p.supabase.auth.signOut({ scope: 'local' })),
    );
    assert.equal(seconds, 0);
    assert.equal(p.stored(), undefined);
    assert.equal(p.renewals(), 1);
    assert.equal(p.results.length, 1);
  });

  test('sign-out does not wait for a renewal without an answer either', async (t) => {
    const p = phone(t, () => new Promise<Response>(() => {}));
    void p.supabase.auth.getSession();
    await settle();
    const { seconds } = await run(
      t,
      p.filter.whileSigningOut(() => p.supabase.auth.signOut({ scope: 'local' })),
    );
    assert.equal(seconds, 0);
    assert.equal(p.stored(), undefined);
    assert.deepEqual(p.results, []);
  });
});

describe('while the server is not there', () => {
  const url = 'https://project.supabase.test/auth/v1/token?grant_type=refresh_token';
  const settled = async (work: Promise<unknown>) => {
    let done = false;
    work.then(
      () => (done = true),
      () => (done = true),
    );
    await settle();
    return done;
  };

  test('a renewal waits, is not counted, and is sent as soon as it is there', async (t) => {
    t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: NOW });
    const results: RenewalResult[] = [];
    let sent = 0;
    const filter = createRenewalFilter(
      async () => (sent++, json(200, renewed())),
      (result) => results.push(result),
      false,
    );
    const renewal = filter.fetch(url);
    t.mock.timers.tick(3 * 3_600_000);
    assert.equal(await settled(renewal), false);
    assert.equal(sent, 0);
    assert.deepEqual(results, []);
    filter.setServerThere(true);
    assert.equal((await renewal).status, 200);
    assert.deepEqual(results, [{ kind: 'renewed' }]);
  });

  test('other requests do not wait; a sign-out ends the waiting at once', async () => {
    let sent = 0;
    const filter = createRenewalFilter(
      async () => (sent++, new Response('x')),
      () => {},
      false,
    );
    await filter.fetch('https://project.supabase.test/auth/v1/token?grant_type=password');
    assert.equal(sent, 1);
    const renewal = filter.fetch(url);
    assert.equal(await settled(renewal), false);
    await filter.whileSigningOut(async () => {});
    assert.equal((await renewal).status, 400);
    assert.equal(sent, 1);
  });

  test('one already sent is not cut off when the server goes away', async () => {
    let answer = (_: Response) => {};
    const filter = createRenewalFilter(
      () => new Promise<Response>((resolve) => (answer = resolve)),
      () => {},
    );
    const renewal = filter.fetch(url);
    await settle();
    filter.setServerThere(false);
    answer(json(200, renewed()));
    assert.equal((await renewal).status, 200);
  });
});

describe('a sign-out that hangs', () => {
  test('after 10 seconds the next user signs in, renews, and stays signed in', async (t) => {
    const p = phone(t, ({ url }) => {
      if (url.includes('grant_type=refresh_token')) return json(200, renewed());
      // Signed in with a token that has already run out, so it must renew.
      return json(200, session({ refresh_token: 'SECRET-refresh-new' }));
    });
    void p.filter.whileSigningOut(() => new Promise(() => {}));
    await settle();
    t.mock.timers.tick(10_000);
    const signIn = await run(
      t,
      p.supabase.auth.signInWithPassword({ email: 'carer@test.local', password: 'fake' }),
    );
    assert.equal(signIn.value.error, null);
    const { value } = await run(t, p.supabase.auth.getSession());
    assert.equal(p.renewals(), 1);
    assert.equal(value.data.session?.access_token, 'SECRET-access-2');
    assert.equal(JSON.parse(p.stored() ?? '').refresh_token, 'SECRET-refresh-2');
    assert.deepEqual(p.results, [{ kind: 'renewed' }]);
  });

  test('an old limit does not cut short the next sign-out', async (t) => {
    const p = phone(t, () => json(200, renewed()));
    await p.filter.whileSigningOut(async () => {});
    t.mock.timers.tick(5_000);
    void p.filter.whileSigningOut(() => new Promise(() => {}));
    t.mock.timers.tick(5_000);
    const answer = await p.filter.fetch(
      'https://project.supabase.test/auth/v1/token?grant_type=refresh_token',
    );
    assert.equal(answer.status, 400);
    assert.equal(p.renewals(), 0);
  });
});

describe('no token gets out', () => {
  for (const [name, answer] of [
    ['no network', noNetwork],
    ['an unclear answer that repeats the tokens', () => json(401, { ...session(), message: 'SECRET-refresh' })],
    ['a text that repeats the tokens', () => new Response('SECRET-refresh', { status: 403 })],
  ] as const) {
    test(name, async (t) => {
      const p = phone(t, answer);
      p.supabase.auth.onAuthStateChange(() => {});
      const { value } = await run(t, p.supabase.auth.getSession());
      const seen = [value.error, ...p.logged].map((item) =>
        item instanceof Error
          ? `${item.name} ${item.message} ${item.stack} ${JSON.stringify(item)} ${String(item.cause)}`
          : JSON.stringify(item),
      );
      assert.ok(p.kept());
      assert.ok(seen.length > 1);
      assert.doesNotMatch(seen.join('\n') + JSON.stringify(p.results), /SECRET/);
    });
  }

  test('a failing report does not change the outcome', async () => {
    const { fetch } = createRenewalFilter(
      async () => json(200, renewed()),
      () => {
        throw new Error('report failed');
      },
    );
    const url = 'https://project.supabase.test/auth/v1/token?grant_type=refresh_token';
    assert.equal((await fetch(url)).status, 200);
  });
});
