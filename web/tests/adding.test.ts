// The visits that are being added (Task 19b, lib/adding.ts). Fake data only.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { createAdding } from '../lib/adding.ts';
import type { AddResult } from '../lib/call-result.ts';
import type { NewVisit } from '../lib/manager-api.ts';
import { MESSAGES } from '../lib/words.ts';

const settled = () => new Promise((resolve) => setImmediate(resolve));

const VISIT: NewVisit = { clientId: 'client-1', memberId: 'member-1', start: 1000, end: 2000 };
const ADDED: AddResult = { kind: 'added', visitId: 'visit-1' };
const REFUSED: AddResult = { kind: 'not_added', words: 'No. Nothing was added.', leave: null };
const UNKNOWN: AddResult = { kind: 'unknown', words: MESSAGES.addUnknown };

function app() {
  const calls: {
    visit: NewVisit;
    answer: (result: AddResult | null) => void;
    fail: () => void;
  }[] = [];
  const adding = createAdding({
    addVisit: (visit) =>
      new Promise((resolve, reject) => {
        calls.push({ visit, answer: resolve, fail: () => reject(new Error('fake client')) });
      }),
  });
  const send = (visit = VISIT, plan = 'Test plan') => adding.send(visit, plan, '2026-12-31');
  const shown = () => adding.list().map((one) => `${one.plan}: ${one.state}, ${one.words}`);
  return { adding, calls, send, shown };
}

describe('what became of a visit', () => {
  it('shows that it is on its way, then the result', async () => {
    for (const [result, words] of [
      [ADDED, MESSAGES.added],
      [REFUSED, 'No. Nothing was added.'],
      [UNKNOWN, MESSAGES.addUnknown],
    ] as const) {
      const { calls, send, shown, adding } = app();
      const told = send();
      assert.deepEqual(shown(), [`Test plan: sending, ${MESSAGES.sending}`]);
      calls[0].answer(result);
      assert.equal(await told, result.kind);
      assert.deepEqual(shown(), [`Test plan: ${result.kind}, ${words}`]);
      assert.equal(adding.list()[0].day, '2026-12-31');
    }
  });

  it('a call that breaks is "we do not know", without the error', async () => {
    const { calls, send, shown } = app();
    const told = send();
    calls[0].fail();
    assert.equal(await told, 'unknown');
    assert.deepEqual(shown(), [`Test plan: unknown, ${MESSAGES.addUnknown}`]);
  });

  it('never says that the visit is the only one', () => {
    assert.doesNotMatch(MESSAGES.added, /\b(one|once|only)\b/i);
  });
});

describe('two visits', () => {
  it('each keeps its own result, the newest on top', async () => {
    const { calls, send, shown } = app();
    void send();
    void send({ ...VISIT, start: 1500 }, 'Second plan');
    assert.equal(calls.length, 2);
    calls[1].answer(ADDED);
    calls[0].answer(REFUSED);
    await settled();
    assert.deepEqual(shown(), [
      `Second plan: added, ${MESSAGES.added}`,
      'Test plan: not_added, No. Nothing was added.',
    ]);
  });

  it('the same visit while it is on its way is not sent again', async () => {
    const { calls, send, shown } = app();
    const told = [send(), send()];
    assert.equal(calls.length, 1);
    assert.equal(shown().length, 1);
    calls[0].answer(REFUSED);
    assert.deepEqual(await Promise.all(told), ['not_added', 'not_added']);
    // Afterwards it is a new wish.
    void send();
    assert.equal(calls.length, 2);
  });
});

describe('a day of visits, added one after the other', () => {
  it('older good news goes, everything else stays', async () => {
    const { calls, send, shown } = app();
    for (const [i, result] of [ADDED, UNKNOWN, ADDED, REFUSED, ADDED].entries()) {
      void send({ ...VISIT, start: i }, `Plan ${i + 1}`);
      calls[i].answer(result);
      await settled();
    }
    assert.deepEqual(shown(), [
      `Plan 5: added, ${MESSAGES.added}`,
      'Plan 4: not_added, No. Nothing was added.',
      `Plan 2: unknown, ${MESSAGES.addUnknown}`,
    ]);
  });

  it('three that were added leave one', async () => {
    const { calls, send, shown } = app();
    for (const i of [0, 1, 2]) {
      void send({ ...VISIT, start: i }, `Plan ${i + 1}`);
      calls[i].answer(ADDED);
      await settled();
    }
    assert.deepEqual(shown(), [`Plan 3: added, ${MESSAGES.added}`]);
  });
});

describe('closing', () => {
  it('takes a result away, but not a visit that is on its way', async () => {
    const { adding, calls, send, shown } = app();
    void send();
    const [{ number }] = adding.list();
    adding.close(number);
    assert.equal(shown().length, 1);
    calls[0].answer(UNKNOWN);
    await settled();
    adding.close(number);
    assert.deepEqual(shown(), []);
  });
});

describe('the screen', () => {
  it('hears of every change, and gets the same list until then', async () => {
    const { adding, calls, send } = app();
    let heard = 0;
    const stop = adding.listen(() => (heard += 1));
    const before = adding.list();
    assert.equal(adding.list(), before);
    void send();
    assert.notEqual(adding.list(), before);
    calls[0].answer(ADDED);
    await settled();
    assert.equal(heard, 2);
    stop();
    void send();
    assert.equal(heard, 2);
  });

  it('shows no result when this tab is leaving', async () => {
    const { calls, send, shown } = app();
    const told = send();
    calls[0].answer(null);
    assert.equal(await told, null);
    assert.deepEqual(shown(), [`Test plan: sending, ${MESSAGES.sending}`]);
  });
});
