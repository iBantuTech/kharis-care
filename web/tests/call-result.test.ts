// What an answer of the server means (Task 19b, lib/call-result.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { addResult, readResult, type Reply } from '../lib/call-result.ts';
import { ADD_VISIT_REFUSALS, MESSAGES, READ_REFUSALS } from '../lib/words.ts';

const ID = '00000000-0000-4000-8000-000000000001';

const raised = (message: string, code = 'P0001', status = 400): Reply => ({
  kind: 'answered',
  status,
  data: null,
  error: { code, message },
});
const good = (data: unknown): Reply => ({ kind: 'answered', status: 200, data, error: null });

// Stands in for the readers of visit-view.ts: text is good, the rest is not.
const readText = (data: unknown) => (typeof data === 'string' ? data : null);

const NOT_SIGNED_IN: Reply = raised('JWT expired', 'PGRST303', 401);
const NO_CONNECTION: Reply = { kind: 'no_connection' };
const TIMED_OUT: Reply = { kind: 'timed_out' };
const SECRET = 'Failing row contains (Test Client B3, 1940-02-28)';

// Everything whose result nobody can be sure of.
const UNCLEAR: [string, Reply][] = [
  ['an unknown text', raised(SECRET)],
  ['a known text with another code', raised('A client is required', 'XX000', 500)],
  ['a known read refusal with another code', raised('You cannot see this visit', '22000')],
  ['not allowed (403)', raised('permission denied for function add_visit', '42501', 403)],
  ['a time limit in the database', raised('canceling statement', '57014', 500)],
  ['a web page from something in between', { kind: 'answered', status: 502, data: '<html>', error: null }],
  ['an error without a code', raised('', '', 503)],
  ['a good answer that is not understood', good({ odd: true })],
  ['a good answer that is empty', good(null)],
];

describe('reading', () => {
  it('gives the data of a good answer', () => {
    assert.deepEqual(readResult(good('fine'), readText), { kind: 'data', data: 'fine' });
  });

  it('refused, sign-in ended, no connection, too long and unknown all differ', () => {
    const replies = [
      raised('You cannot see this visit'),
      NOT_SIGNED_IN,
      NO_CONNECTION,
      TIMED_OUT,
      raised(SECRET),
    ];
    const results = replies.map((reply) => readResult(reply, readText));
    assert.deepEqual(
      results.map((result) => result.kind),
      ['refused', 'sign_in_ended', 'no_connection', 'timed_out', 'unknown'],
    );
    const words = results.map((result) => (result.kind === 'data' ? '' : result.words));
    assert.equal(new Set([...words, MESSAGES.noVisits]).size, 6);
  });

  it('everything unclear is "Something went wrong", without the server\'s text', () => {
    for (const [name, reply] of UNCLEAR) {
      assert.deepEqual(
        readResult(reply, readText),
        { kind: 'unknown', words: MESSAGES.readFailed, leave: null },
        name,
      );
    }
  });

  it('an empty list is data, not a problem', () => {
    assert.deepEqual(readResult(good([]), (data) => data as unknown[]), { kind: 'data', data: [] });
  });

  it('leaves the page only when the refusal is about the person', () => {
    const leaving = Object.keys(READ_REFUSALS).flatMap((text) => {
      const result = readResult(raised(text), readText);
      return result.kind !== 'data' && result.leave ? [[text, result.leave]] : [];
    });
    assert.deepEqual(leaving.sort(), [
      ['You are not a member of an agency', 'not_active'],
      ['You must be signed in to see care records', 'ended'],
      ['Your access changed while this request was running', 'access_changed'],
      ['Your role cannot see this', 'not_for_carers'],
    ]);
  });

  it('a call that was not sent says why', () => {
    const why = (reason: 'no_connection' | 'sign_in_ended') =>
      readResult({ kind: 'not_sent', why: reason }, readText).kind;
    assert.equal(why('no_connection'), 'no_connection');
    assert.equal(why('sign_in_ended'), 'sign_in_ended');
  });
});

describe('adding a visit', () => {
  const add = (reply: Reply) => addResult(reply, readText);

  it('added, with the id of the visit', () => {
    assert.deepEqual(add(good(ID)), { kind: 'added', visitId: ID });
  });

  it('every known refusal says that nothing was added', () => {
    for (const text of Object.keys(ADD_VISIT_REFUSALS)) {
      const result = add(raised(text));
      assert.equal(result.kind, 'not_added', text);
      assert.match(result.kind === 'not_added' ? result.words : '', /Nothing was added\.$/);
    }
  });

  it('leaves the page only when the refusal is about the person', () => {
    const leaving = Object.keys(ADD_VISIT_REFUSALS).flatMap((text) => {
      const result = add(raised(text));
      return result.kind === 'not_added' && result.leave ? [[text, result.leave]] : [];
    });
    assert.deepEqual(leaving.sort(), [
      ['You are not a member of an agency', 'not_active'],
      ['You must be signed in to schedule a visit', 'ended'],
      ['Your access changed while this request was running', 'access_changed'],
      ['Your role cannot schedule visits', 'not_for_carers'],
    ]);
  });

  it('everything unclear, no connection and too long: "We do not know"', () => {
    const all: [string, Reply][] = [
      ...UNCLEAR,
      ['no connection', NO_CONNECTION],
      ['too long', TIMED_OUT],
    ];
    for (const [name, reply] of all) {
      assert.deepEqual(add(reply), { kind: 'unknown', words: MESSAGES.addUnknown }, name);
    }
  });

  it('a sign-in that was not accepted never reached the function', () => {
    assert.deepEqual(add(NOT_SIGNED_IN), {
      kind: 'not_added',
      words: MESSAGES.signInEnded,
      leave: 'ended',
    });
  });

  it('a call that was not sent keeps the form: nothing was changed', () => {
    assert.deepEqual(add({ kind: 'not_sent', why: 'no_connection' }), {
      kind: 'not_added',
      words: MESSAGES.noConnection,
      leave: null,
    });
  });

  it('only a known refusal says "Nothing was added"', () => {
    const others: Reply[] = [
      ...UNCLEAR.map(([, reply]) => reply),
      NOT_SIGNED_IN,
      NO_CONNECTION,
      TIMED_OUT,
      { kind: 'not_sent', why: 'no_connection' },
      { kind: 'not_sent', why: 'sign_in_ended' },
    ];
    for (const reply of others) {
      const result = add(reply);
      assert.doesNotMatch(result.kind === 'added' ? '' : result.words, /nothing was added/i);
    }
  });
});
