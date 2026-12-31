// Every call to the database (Task 19b, lib/manager-api.ts). The real Supabase
// package, a fake server, and a sign-in that the test controls. Fake data only.

import assert from 'node:assert/strict';
import { beforeEach, describe, it } from 'node:test';

import type { SupabaseClient } from '@supabase/supabase-js';

import { createManagerApi, type NewVisit } from '../lib/manager-api.ts';
import type { Ready, SignIn } from '../lib/sign-in.ts';
import { createServer } from '../lib/supabase.ts';
import { MESSAGES } from '../lib/words.ts';

const ID = '00000000-0000-4000-8000-000000000001';
const OTHER = '00000000-0000-4000-8000-000000000003';
const CARER = '00000000-0000-4000-8000-000000000002';
const OWN_AGENCY = new RegExp(`[?&]id=eq\\.${ID}(&|$)`);
const NOW = Date.parse('2026-12-31T09:00:00Z');
const SECRET = 'Failing row contains (Test Client B3, 1940-02-28)';

type Give = Response | 'offline' | 'never';
type Sent = { call: string; query: string; body: unknown };

const json = (body: unknown, status = 200): Response =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
const raised = (message: string, code = 'P0001', status = 400) => () =>
  json({ code, message, details: SECRET, hint: null }, status);

const MANAGER = { agency_id: ID, full_name: 'Owner B', role: 'admin', status: 'active' };
const DAY = { from: '2026-12-31', days: 1, time_zone: 'Europe/London', visits: [] };

const VISIT: NewVisit = {
  clientId: ID,
  memberId: CARER,
  start: Date.parse('2026-12-31T10:00:00Z'),
  end: Date.parse('2026-12-31T11:00:00Z'),
};

let sent: Sent[];
let reports: string[];
let signInDid: string[];
let ready: () => Promise<Ready<SupabaseClient>>;
// Is this tab's sign-in still the current one?
let current: boolean;
let answers: Record<string, () => Give>;
let addingNow: number;

const send: typeof fetch = async (input, init) => {
  const url = new URL(String(input));
  const call = url.pathname.replace('/rest/v1/', '').replace('rpc/', '');
  sent.push({
    call,
    query: decodeURIComponent(url.search),
    body: typeof init?.body === 'string' ? JSON.parse(init.body) : null,
  });
  const give = answers[call]();
  if (give === 'offline') throw new TypeError(SECRET);
  if (give !== 'never') return give;
  return new Promise((_, reject) => {
    init?.signal?.addEventListener('abort', () => reject(new DOMException('x', 'AbortError')));
  });
};

const connection = createServer('http://fake.local', 'sb_publishable_fake', send).connect('token');

const signIn: SignIn<SupabaseClient> = {
  signedIn: () => current,
  signIn: () => assert.fail('not from here'),
  ready: () => ready(),
  check: () => current,
  watch: () => 'active',
  activity: () => {},
  signOut: () => assert.fail('not from here'),
  turnAway: async (why) => void signInDid.push(why),
  async whileAdding(work) {
    addingNow += 1;
    try {
      return await work();
    } finally {
      addingNow -= 1;
    }
  },
};

// Long enough for a busy laptop.
const LIMIT_MS = 500;
const api = createManagerApi(
  signIn,
  (call, code) => void reports.push(`${call}: ${code}`),
  () => NOW,
  LIMIT_MS,
);

const open = () => new AbortController().signal;
const calls = () => sent.map(({ call }) => call).sort();

beforeEach(() => {
  sent = [];
  reports = [];
  signInDid = [];
  current = true;
  addingNow = 0;
  ready = async () => ({ kind: 'ready', connection, userId: 'user-1' });
  answers = {
    memberships: () => json([MANAGER]),
    agencies: () => json([{ name: 'Agency B', time_zone: 'Europe/London' }]),
    role_surface_settings: () => json([{ allow_dashboard: true }]),
    list_visits: () => json(DAY),
    read_visit: raised('You cannot see this visit'),
    list_clients_to_schedule: () => json({ clients: [{ client_id: ID, display_name: 'Test Client' }] }),
    my_team: () => json([{ membership_id: CARER, full_name: 'Carer B', status: 'active' }]),
    add_visit: () => json(ID),
  };
});

describe('who is signed in', () => {
  it('asks for the own row only, and for the settings of that role', async () => {
    assert.deepEqual(await api.whoAmI(open()), {
      kind: 'data',
      data: { userId: 'user-1', agencyId: ID, name: 'Owner B', agencyName: 'Agency B' },
    });
    assert.deepEqual(calls(), ['agencies', 'memberships', 'role_surface_settings']);
    assert.match(sent[0].query, /[?&]user_id=eq\.user-1(&|$)/);
    assert.match(sent.find(({ call }) => call === 'agencies')?.query ?? '', OWN_AGENCY);
    const settings = sent.find(({ call }) => call === 'role_surface_settings');
    assert.match(settings?.query ?? '', /agency_id=eq\.0.*role=eq\.admin/);
  });

  it('a member without a recorded name may come in', async () => {
    answers.memberships = () => json([{ ...MANAGER, full_name: null }]);
    const me = await api.whoAmI(open());
    assert.equal(me?.kind === 'data' ? me.data.name : '', null);
  });

  const refused: [string, () => void, string][] = [
    ['nobody (deactivated)', () => (answers.memberships = () => json([])), 'not_active'],
    ['deactivated', () => (answers.memberships = () => json([{ ...MANAGER, status: 'deactivated' }])), 'not_active'],
    ['invited, not active yet', () => (answers.memberships = () => json([{ ...MANAGER, status: 'invited' }])), 'not_active'],
    ['a carer', () => (answers.memberships = () => json([{ ...MANAGER, role: 'carer' }])), 'not_for_carers'],
    [
      'a role without the dashboard',
      () => (answers.role_surface_settings = () => json([{ allow_dashboard: false }])),
      'dashboard_off',
    ],
    ['a sign-in that the server does not accept', () => (answers.memberships = raised('JWT expired', 'PGRST303', 401)), 'ended'],
  ];
  for (const [who, prepare, why] of refused) {
    it(`${who}: signed out with its own reason`, async () => {
      prepare();
      assert.equal(await api.whoAmI(open()), null);
      assert.deepEqual(signInDid, [why]);
    });
  }

  it('a carer is refused also when the dashboard is on for carers', async () => {
    answers.memberships = () => json([{ ...MANAGER, role: 'carer' }]);
    assert.equal(await api.whoAmI(open()), null);
    assert.deepEqual(calls(), ['memberships']);
  });

  const unknown: [string, () => void][] = [
    ['no network', () => (answers.memberships = () => 'offline')],
    ['no answer in time', () => (answers.agencies = () => 'never')],
    ['the setting is missing', () => (answers.role_surface_settings = () => json([]))],
    ['the setting cannot be read', () => (answers.role_surface_settings = raised('x', '42501', 403))],
    ['the agency is missing', () => (answers.agencies = () => json([]))],
    ['a role we do not know', () => (answers.memberships = () => json([{ ...MANAGER, role: 'auditor' }]))],
    ['not rows', () => (answers.memberships = () => json('x'))],
  ];
  for (const [what, prepare] of unknown) {
    it(`${what}: not let in, not signed out, "could not check"`, async () => {
      prepare();
      const me = await api.whoAmI(open());
      assert.ok(me && me.kind !== 'data');
      assert.equal(
        me.words,
        what === 'no network' ? MESSAGES.notCheckedNoConnection : MESSAGES.notChecked,
      );
      assert.deepEqual(signInDid, []);
    });
  }
});

describe('a day and a visit', () => {
  it('today sends no date; another day sends it', async () => {
    const today = await api.readDay(null, open());
    assert.equal(today?.kind === 'data' ? today.data.day : '', '2026-12-31');
    await api.readDay('2026-12-30', open());
    assert.deepEqual(
      sent.map(({ call, body }) => [call, body]),
      [
        ['list_visits', {}],
        ['list_visits', { p_from: '2026-12-30' }],
      ],
    );
  });

  it('a wrong day or a damaged visit id: words, and NO call', async () => {
    const results = [
      await api.readDay('2026-02-30', open()),
      await api.readDay('', open()),
      await api.readVisit('abc', open()),
    ];
    assert.deepEqual(
      results.map((result) => (result && result.kind !== 'data' ? result.words : '')),
      [MESSAGES.wrongDay, MESSAGES.wrongDay, MESSAGES.wrongVisit],
    );
    assert.deepEqual(sent, []);
  });

  it('one view is one call, whatever comes back', async () => {
    const all: (() => Give)[] = [
      () => json(DAY),
      () => json({}, 503),
      () => 'offline',
      () => 'never',
      raised('Choose fewer days'),
    ];
    for (const give of all) {
      sent = [];
      answers.list_visits = give;
      await api.readDay(null, open());
      assert.deepEqual(calls(), ['list_visits']);
    }
  });

  it('refused, no network, too long and unknown stay four different things', async () => {
    const kinds: (string | undefined)[] = [];
    for (const give of [
      raised('Choose fewer days'),
      () => 'offline' as const,
      () => 'never' as const,
      raised(SECRET),
      // The package makes an empty list of this.
      () => json([], 404),
    ]) {
      answers.list_visits = give;
      kinds.push((await api.readDay(null, open()))?.kind);
    }
    assert.deepEqual(kinds, ['refused', 'no_connection', 'timed_out', 'unknown', 'unknown']);
    assert.deepEqual(signInDid, []);
  });

  it('a refusal about one visit has its words and signs nobody out', async () => {
    const result = await api.readVisit(ID, open());
    assert.equal(result && result.kind !== 'data' && result.words, 'You cannot see this visit.');
    assert.deepEqual(sent[0].body, { p_visit_id: ID });
    assert.deepEqual(signInDid, []);
  });

  it('a refusal about the person signs out, and gives nothing to show', async () => {
    const all: [string, string][] = [
      ['You are not a member of an agency', 'not_active'],
      ['Your role cannot see this', 'not_for_carers'],
      ['Your access changed while this request was running', 'access_changed'],
    ];
    for (const [text, why] of all) {
      signInDid = [];
      answers.list_visits = raised(text);
      assert.equal(await api.readDay(null, open()), null);
      assert.deepEqual(signInDid, [why]);
    }
  });
});

describe('the sign-in and the view around a call', () => {
  it('without a sign-in nothing is sent', async () => {
    ready = async () => ({ kind: 'not_sent', why: 'sign_in_ended' });
    assert.equal(await api.readDay(null, open()), null);
    assert.equal(await api.addVisit(VISIT), null);
    ready = async () => ({ kind: 'not_sent', why: 'no_connection' });
    assert.equal((await api.readDay(null, open()))?.kind, 'no_connection');
    assert.deepEqual(await api.addVisit(VISIT), {
      kind: 'not_added',
      words: MESSAGES.noConnection,
      leave: null,
    });
    assert.deepEqual(sent, []);
  });

  it('a view that was closed while the tab was hidden sends nothing', async () => {
    const view = new AbortController();
    const waiting = ready;
    ready = async () => {
      view.abort();
      return waiting();
    };
    assert.equal(await api.readDay(null, view.signal), null);
    assert.deepEqual(sent, []);
  });

  it('a view that is closed during the call shows nothing', async () => {
    const view = new AbortController();
    answers.list_visits = () => {
      setTimeout(() => view.abort(), 5);
      return 'never';
    };
    assert.equal(await api.readDay(null, view.signal), null);
    assert.deepEqual(reports, []);
  });

  it('a sign-in that changed during the call: nothing to show, for a refusal too', async () => {
    for (const give of [() => json(DAY), raised('Your role cannot see this')]) {
      current = true;
      answers.list_visits = () => {
        current = false;
        return give();
      };
      assert.equal(await api.readDay(null, open()), null);
    }
    assert.deepEqual(signInDid, []);
  });
});

describe('the choices of the form', () => {
  it('clients, people and the time zone, each asked once', async () => {
    assert.deepEqual(await api.readFormChoices(ID, open()), {
      kind: 'data',
      data: {
        clients: [{ id: ID, name: 'Test Client' }],
        people: [{ id: CARER, name: 'Carer B' }],
        zone: 'Europe/London',
      },
    });
    assert.deepEqual(calls(), ['agencies', 'list_clients_to_schedule', 'my_team']);
    assert.match(sent.find(({ call }) => call === 'agencies')?.query ?? '', OWN_AGENCY);
  });

  it('one that fails: a problem, never an empty choice', async () => {
    const all: [string, () => Give][] = [
      ['list_clients_to_schedule', () => 'offline'],
      ['my_team', () => json([])],
      ['agencies', () => json([])],
      ['agencies', () => json([{ time_zone: 'Nowhere' }])],
    ];
    const good = { ...answers };
    for (const [call, give] of all) {
      answers = { ...good, [call]: give };
      const result = await api.readFormChoices(ID, open());
      assert.ok(result && result.kind !== 'data', call);
    }
  });
});

describe('adding a visit', () => {
  it('sends the two moments, and gives the id of the visit', async () => {
    assert.deepEqual(await api.addVisit(VISIT), { kind: 'added', visitId: ID });
    assert.deepEqual(sent[0].body, {
      p_client_id: ID,
      p_assigned_member_id: CARER,
      p_planned_start: '2026-12-31T10:00:00.000Z',
      p_planned_end: '2026-12-31T11:00:00.000Z',
    });
  });

  it('pressed twice: sent once, one answer; afterwards a new visit can be added', async () => {
    const [first, second] = await Promise.all([api.addVisit(VISIT), api.addVisit(VISIT)]);
    assert.deepEqual(first, second);
    assert.deepEqual(calls(), ['add_visit']);
    await api.addVisit(VISIT);
    assert.equal(sent.length, 2);
  });

  it('another visit while the first is on its way: its own call and its own answer', async () => {
    const others: NewVisit[] = [
      { ...VISIT, clientId: OTHER },
      { ...VISIT, memberId: OTHER },
      { ...VISIT, start: VISIT.start + 1 },
      { ...VISIT, end: VISIT.end + 1 },
    ];
    // The server gives each visit its own id; the third is refused.
    let number = 0;
    answers.add_visit = () => {
      number += 1;
      return number === 3
        ? raised('That person is not in your branch')()
        : json(`00000000-0000-4000-8000-00000000010${number}`);
    };
    const results = await Promise.all([VISIT, ...others].map((visit) => api.addVisit(visit)));
    assert.equal(sent.length, 5);
    assert.deepEqual(
      results.map((result) => (result?.kind === 'added' ? result.visitId.at(-1) : result?.kind)),
      ['1', '2', 'not_added', '4', '5'],
    );
  });

  it('is marked as being added until the answer is here', async () => {
    let during = 0;
    answers.add_visit = () => {
      during = addingNow;
      return json(ID);
    };
    await api.addVisit(VISIT);
    assert.equal(during, 1);
    assert.equal(addingNow, 0);
  });

  it('no answer, or one we do not understand: "We do not know"', async () => {
    const all: (() => Give)[] = [
      () => 'offline',
      () => 'never',
      () => json({}, 500),
      () => json('not an id'),
      raised(SECRET),
    ];
    for (const give of all) {
      answers.add_visit = give;
      assert.deepEqual(await api.addVisit(VISIT), { kind: 'unknown', words: MESSAGES.addUnknown });
    }
    assert.equal(sent.length, all.length);
  });

  it('a refusal about the plan keeps the form; about the person signs out', async () => {
    answers.add_visit = raised('That person is not in your branch');
    const plan = await api.addVisit(VISIT);
    assert.equal(plan?.kind === 'not_added' && plan.words, 'That person is not in your team. Nothing was added.');
    assert.deepEqual(signInDid, []);
    answers.add_visit = raised('Your role cannot schedule visits');
    assert.equal(await api.addVisit(VISIT), null);
    assert.deepEqual(signInDid, ['not_for_carers']);
  });
});

describe('what is reported', () => {
  it('only the name of the call and a short code, only when we do not know why', async () => {
    answers.list_visits = raised(SECRET, '42501', 403);
    await api.readDay(null, open());
    answers.list_visits = raised(SECRET, SECRET);
    await api.readDay(null, open());
    answers.list_visits = () => json({ visits: SECRET });
    await api.readDay(null, open());
    answers.add_visit = () => json(SECRET);
    await api.addVisit(VISIT);
    answers.list_visits = () => 'offline';
    await api.readDay(null, open());
    await api.readVisit(ID, open());
    assert.deepEqual(reports, [
      'list_visits: 42501',
      'list_visits: no code',
      'list_visits: not understood',
      'add_visit: not understood',
    ]);
  });
});
