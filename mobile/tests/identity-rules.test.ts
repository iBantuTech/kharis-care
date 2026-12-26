// Tests for src/lib/identity-rules.ts (Task 14b): only a clear answer from our
// own server may sign a carer out. Run with: npm test
// Part of it uses the real Supabase library. Fake data only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { createClient } from '@supabase/supabase-js';

import {
  afterLookup,
  type Identity,
  type MembershipReply,
  readIdentityCopy,
  sortMembershipReply,
} from '../src/lib/identity-rules.ts';

const ME: Identity = { userId: 'user-a', membershipId: 'member-a', agencyId: 'agency-1' };
const row = (changes: object = {}) => ({
  id: 'member-a',
  agency_id: 'agency-1',
  user_id: 'user-a',
  status: 'active',
  ...changes,
});
const reply = (changes: Partial<MembershipReply> = {}): MembershipReply => ({
  status: 200,
  error: null,
  data: [row()],
  count: 1,
  ...changes,
});
const kind = (changes: Partial<MembershipReply>) => sortMembershipReply('user-a', reply(changes)).kind;

describe('the copy on this phone', () => {
  test('nothing saved', () => {
    assert.deepEqual(readIdentityCopy(null), { kind: 'none' });
  });

  test('a good copy: the three ids and nothing else', () => {
    const raw = JSON.stringify({ ...ME, email: 'x@test.local' });
    assert.deepEqual(readIdentityCopy(raw), { kind: 'found', identity: ME });
  });

  test('damaged is "unreadable", never "nothing saved"', () => {
    const damaged = ['', 'x', '{', 'null', '[]', '{}', '"user-a"', '7'];
    for (const key of ['userId', 'membershipId', 'agencyId']) {
      damaged.push(JSON.stringify({ ...ME, [key]: undefined }));
      damaged.push(JSON.stringify({ ...ME, [key]: '' }));
      damaged.push(JSON.stringify({ ...ME, [key]: 5 }));
    }
    for (const raw of damaged) assert.deepEqual(readIdentityCopy(raw), { kind: 'unreadable' }, raw);
  });
});

describe('the reply about the membership', () => {
  test('an active row', () => {
    assert.deepEqual(sortMembershipReply('user-a', reply()), { kind: 'active', identity: ME });
    // The row speaks for itself, also when the count is missing.
    assert.equal(kind({ count: null }), 'active');
  });

  test('clearly not active: no row and the count says 0, or the row says so', () => {
    assert.equal(kind({ data: [], count: 0 }), 'not_active');
    assert.equal(kind({ data: [row({ status: 'deactivated' })] }), 'not_active');
    assert.equal(kind({ data: [row({ status: 'invited' })] }), 'not_active');
  });

  test('an empty list without a count of 0: not checked', () => {
    assert.equal(kind({ data: [], count: null }), 'not_checked');
    assert.equal(kind({ data: [], count: 1 }), 'not_checked');
  });

  test('any error or other status: not checked, whatever the list says', () => {
    for (const status of [0, 201, 204, 206, 302, 400, 401, 403, 404, 408, 429, 500, 502, 503, 511]) {
      for (const error of [null, { message: 'x' }]) {
        assert.equal(kind({ status, error, data: [], count: 0 }), 'not_checked', `${status}`);
        assert.equal(kind({ status, error, data: null, count: null }), 'not_checked', `${status}`);
      }
    }
    assert.equal(kind({ error: { message: 'x' }, data: [], count: 0 }), 'not_checked');
  });

  test('not a list, or not our row: not checked', () => {
    for (const data of [null, undefined, '', '<html>', {}, { data: [] }, 0]) {
      assert.equal(kind({ data, count: 0 }), 'not_checked');
    }
    const rows = [
      null,
      'x',
      {},
      row({ user_id: 'user-b' }),
      row({ user_id: undefined, status: 'deactivated' }),
      row({ id: '' }),
      row({ agency_id: null }),
      row({ status: undefined }),
      row({ status: 'something new' }),
    ];
    for (const one of rows) assert.equal(kind({ data: [one] }), 'not_checked', JSON.stringify(one));
    assert.equal(kind({ data: [row(), row()], count: 2 }), 'not_checked');
  });
});

describe('what happens next', () => {
  const active = { kind: 'active', identity: { ...ME, membershipId: 'member-new' } } as const;

  test('active: open with what the server says', () => {
    for (const copy of [ME, null]) {
      assert.deepEqual(afterLookup(active, copy), { next: 'open', identity: active.identity });
    }
  });

  test('not active: sign out', () => {
    for (const copy of [ME, null]) {
      assert.deepEqual(afterLookup({ kind: 'not_active' }, copy), { next: 'sign_out' });
    }
  });

  test('not checked: open with the own copy; without one, finish online', () => {
    assert.deepEqual(afterLookup({ kind: 'not_checked' }, ME), { next: 'open', identity: ME });
    assert.deepEqual(afterLookup({ kind: 'not_checked' }, null), { next: 'finish_online' });
  });
});

describe('through the real Supabase library', () => {
  async function ask(answer: () => Response) {
    const supabase = createClient('https://project.supabase.test', 'sb_publishable_fake', {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { fetch: async () => answer() },
    });
    const got = await supabase
      .from('memberships')
      .select('id, agency_id, user_id, status', { count: 'exact' })
      .eq('user_id', 'user-a')
      .retry(false);
    return sortMembershipReply('user-a', got).kind;
  }
  const answer = (status: number, body: string, range?: string) => () =>
    new Response(body, { status, headers: range ? { 'content-range': range } : {} });

  test('what our server sends', async () => {
    assert.equal(await ask(answer(200, JSON.stringify([row()]), '0-0/1')), 'active');
    assert.equal(await ask(answer(200, '[]', '*/0')), 'not_active');
  });

  test('everything else: not checked', async () => {
    const others = [
      // The library turns this one into status 200, no error, an empty list.
      answer(404, '[]'),
      answer(200, '[]'),
      answer(200, '<html>Sign in to Wi-Fi</html>'),
      answer(200, ''),
      answer(200, '{}'),
      answer(200, 'null'),
      answer(401, '{"code":"42501","message":"permission denied"}'),
      answer(403, '<html>'),
      answer(404, ''),
      answer(429, '{}'),
      answer(500, ''),
      answer(503, '[]', '*/0'),
      () => {
        throw new TypeError('Network request failed');
      },
    ];
    for (const [i, other] of others.entries()) assert.equal(await ask(other), 'not_checked', `${i}`);
  });
});
