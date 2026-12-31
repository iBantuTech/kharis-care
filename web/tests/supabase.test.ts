// What the server's answers mean for the sign-in, and what is sent (Task 19b,
// lib/supabase.ts). The real Supabase package, no network.

import assert from 'node:assert/strict';
import { afterEach, beforeEach, describe, it, mock } from 'node:test';

import { browserLock, CLEAR_REFUSALS, createServer, startAddress } from '../lib/supabase.ts';

// The phone's real list, read only.
const phoneFile = new URL('../../mobile/src/lib/session-rules.ts', import.meta.url);

const KEY = 'sb_publishable_fake';
const TOKEN = 'fake-access-token';
const stop = () => new AbortController().signal;

type Sent = { method?: string; url: string; authorization: string | null; key: string | null };

// A server that always gives this answer.
function serverThat(answer: () => Response) {
  const sent: Sent[] = [];
  const server = createServer('http://fake.local', KEY, async (input, init) => {
    const headers = new Headers(init?.headers);
    sent.push({
      method: init?.method,
      url: String(input).replace('http://fake.local', ''),
      authorization: headers.get('Authorization'),
      key: headers.get('apikey'),
    });
    return answer();
  });
  return { server, sent };
}

const json = (body: unknown, status: number) => () =>
  new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
const refusal = (code: string, status = 400) => json({ code: status, error_code: code, msg: 'x' }, status);

// The package's own output, and ours: nothing may be printed.
const levels = ['log', 'info', 'warn', 'error', 'debug'] as const;
let printed: string[] = [];
beforeEach(() => {
  printed = [];
  for (const level of levels) mock.method(console, level, () => void printed.push(level));
});
afterEach(() => {
  mock.restoreAll();
  assert.deepEqual(printed, []);
});

describe('a renewal', () => {
  it('knows the same clear refusals as the phone', async () => {
    const { readFile } = await import('node:fs/promises');
    const text = await readFile(phoneFile, 'utf8');
    const list = /\[\s*('refresh_token_not_found'[^\]]*)\]/.exec(text)?.[1] ?? '';
    assert.deepEqual(CLEAR_REFUSALS, [...list.matchAll(/'(\w+)'/g)].map((match) => match[1]));
  });

  for (const code of CLEAR_REFUSALS) {
    it(`${code}: refused`, async () => {
      const { server } = serverThat(refusal(code));
      assert.deepEqual(await server.renew('r', stop()), { kind: 'refused' });
    });
  }

  const unclear: [string, () => Response][] = [
    ['too many requests', refusal('over_request_rate_limit', 429)],
    ['a refusal we do not know', refusal('something_new')],
    ['a refusal without a code', json({ message: 'x' }, 403)],
    ['a login page with "forbidden"', () => new Response('<html>', { status: 403 })],
    ['a good answer without a sign-in in it', json({}, 200)],
  ];
  for (const [what, answer] of unclear) {
    it(`${what}: no answer`, async () => {
      const { server } = serverThat(answer);
      assert.deepEqual(await server.renew('r', stop()), { kind: 'no_answer' });
    });
  }
});

describe('signing in', () => {
  it('a problem we do not know is not called a wrong password', async () => {
    const { server } = serverThat(refusal('email_not_confirmed'));
    assert.deepEqual(await server.signIn('a@test.local', 'x', stop()), { kind: 'unknown' });
  });
});

describe('what is sent', () => {
  it('a call carries exactly this sign-in, by POST, with the public key', async () => {
    const { server, sent } = serverThat(json([], 200));
    await server.connect(TOKEN).rpc('list_visits', {});
    assert.deepEqual(sent, [
      {
        method: 'POST',
        url: '/rest/v1/rpc/list_visits',
        authorization: `Bearer ${TOKEN}`,
        key: KEY,
      },
    ]);
  });

  it('nothing is asked again by itself, not even a plain read', async () => {
    const { server, sent } = serverThat(() => new Response('', { status: 503 }));
    await server.connect(TOKEN).from('agencies').select('time_zone');
    assert.equal(sent.length, 1);
  });

  it('a sign-out names this one session only', async () => {
    const { server, sent } = serverThat(() => new Response(null, { status: 204 }));
    await server.end(TOKEN, stop());
    assert.equal(sent.length, 1);
    assert.equal(sent[0].url, '/auth/v1/logout?scope=local');
    assert.equal(sent[0].authorization, `Bearer ${TOKEN}`);
  });
});

describe('the browser lock', () => {
  it('gives up after its limit, and then never does the work', async () => {
    const lock = browserLock(navigator.locks, 30);
    let free = () => {};
    const holding = lock(() => new Promise<string>((resolve) => (free = () => resolve('done'))));
    let ran = false;
    assert.equal(await lock(async () => (ran = true)), null);
    free();
    assert.equal(await holding, 'done');
    assert.equal(ran, false);
  });

  it('passes on what goes wrong in the work, and is free again', async () => {
    const lock = browserLock(navigator.locks, 30);
    await assert.rejects(
      lock(async () => {
        throw new Error('work');
      }),
      /work/,
    );
    assert.equal(await lock(async () => 'free'), 'free');
  });
});

describe('the start address', () => {
  it('says why with a code, and nothing about a person', () => {
    assert.equal(startAddress('signed_out', false), '/?left=signed_out');
    assert.equal(startAddress('ended', true), '/?left=ended&adding=1');
    assert.equal(startAddress('new_sign_in', false), '/');
  });
});
