// What the whole page shows (Task 19b, lib/session.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import type { ReadResult } from '../lib/call-result.ts';
import type { Me } from '../lib/manager-api.ts';
import { createSession } from '../lib/session.ts';

const ME: Me = { userId: 'user-1', agencyId: 'agency-1', name: 'Test Owner', agencyName: 'Test Agency' };
const YES: ReadResult<Me> = { kind: 'data', data: ME };
const NO_NETWORK: ReadResult<Me> = { kind: 'no_connection', words: 'Not checked.', leave: null };

const settled = () => new Promise((resolve) => setImmediate(resolve));

function page(signedIn = true) {
  const answers: ((answer: ReadResult<Me> | null) => void)[] = [];
  const stops: AbortSignal[] = [];
  const about: (string | null)[] = [];
  const session = createSession(
    { signedIn: () => signedIn },
    {
      whoAmI(stop) {
        stops.push(stop);
        return new Promise((resolve) => answers.push(resolve));
      },
    },
    (me) => about.push(me && me.userId),
  );
  const seen: string[] = [];
  const stopListening = session.listen(() => seen.push(session.state().kind));
  return { session, answers, stops, about, seen, stopListening };
}

describe('opening', () => {
  it('shows nothing of the app before the server has said yes', async () => {
    const { session, answers, about, seen } = page();
    assert.deepEqual(session.state(), { kind: 'opening' });
    session.open();
    assert.deepEqual(session.state(), { kind: 'checking' });
    assert.deepEqual(about, []);
    answers[0](YES);
    await settled();
    assert.deepEqual(session.state(), { kind: 'ready', me: ME });
    assert.deepEqual(seen, ['checking', 'ready']);
    assert.deepEqual(about, ['user-1']);
  });

  it('without a sign-in it shows the form and asks the server nothing', () => {
    const { session, answers } = page(false);
    session.open();
    assert.deepEqual(session.state(), { kind: 'sign_in' });
    assert.equal(answers.length, 0);
  });

  it('asks once when React opens the page twice', async () => {
    const { session, answers } = page();
    session.open();
    session.open();
    answers[0](YES);
    await settled();
    session.open();
    session.check();
    assert.equal(answers.length, 1);
    assert.equal(session.state().kind, 'ready');
  });

  it('checks after the form has signed somebody in', async () => {
    const { session, answers } = page(false);
    session.open();
    session.check();
    assert.equal(session.state().kind, 'checking');
    answers[0](YES);
    await settled();
    assert.equal(session.state().kind, 'ready');
  });
});

describe('when it could not check', () => {
  it('says so, lets nobody in, and asks again only when told to', async () => {
    const { session, answers, about } = page();
    session.open();
    answers[0](NO_NETWORK);
    await settled();
    assert.deepEqual(session.state(), { kind: 'problem', words: 'Not checked.' });
    assert.deepEqual(about, []);
    session.open();
    assert.equal(answers.length, 1);

    // Pressed twice: one question.
    session.check();
    session.check();
    assert.equal(answers.length, 2);
    answers[1](YES);
    await settled();
    assert.equal(session.state().kind, 'ready');
  });
});

describe('the end', () => {
  it('a person who may not be here sees nothing', async () => {
    const { session, answers, about } = page();
    session.open();
    answers[0](null);
    await settled();
    assert.deepEqual(session.state(), { kind: 'gone' });
    assert.deepEqual(about, []);
  });

  it('takes the person away at once, also out of the error reports', async () => {
    const { session, answers, about } = page();
    session.open();
    answers[0](YES);
    await settled();
    session.end();
    assert.deepEqual(session.state(), { kind: 'gone' });
    assert.deepEqual(about, ['user-1', null]);
  });

  it('throws a late answer away', async () => {
    const { session, answers, stops, about } = page();
    session.open();
    assert.equal(stops[0].aborted, false);
    session.end();
    assert.equal(stops[0].aborted, true);
    answers[0](YES);
    await settled();
    assert.deepEqual(session.state(), { kind: 'gone' });
    assert.deepEqual(about, [null]);
    session.open();
    session.check();
    assert.equal(answers.length, 1);
    assert.deepEqual(session.state(), { kind: 'gone' });
  });

  it('says nothing of a late failure', async () => {
    const { session, answers } = page();
    session.open();
    session.end();
    answers[0](NO_NETWORK);
    await settled();
    assert.deepEqual(session.state(), { kind: 'gone' });
  });

  it('stops telling a listener that has left', () => {
    const { session, seen, stopListening } = page(false);
    stopListening();
    session.open();
    assert.deepEqual(seen, []);
  });
});
