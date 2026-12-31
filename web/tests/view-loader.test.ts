// One view = one call, and only the newest may show (Task 19b,
// lib/view-loader.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { createViewLoader } from '../lib/view-loader.ts';

const tick = () => new Promise((resolve) => setTimeout(resolve, 5));

// A server whose answers arrive when the test says so.
function slowServer() {
  const calls: {
    name: string;
    signal: AbortSignal;
    answer: (text: string) => void;
    fail: () => void;
  }[] = [];
  const send = (name: string) => (signal: AbortSignal) =>
    new Promise<string>((resolve, reject) => {
      calls.push({ name, signal, answer: resolve, fail: () => reject(new Error('fake')) });
    });
  return { calls, send };
}

function screen() {
  const seen: string[] = [];
  return {
    seen,
    show: (text: string) => void seen.push(text),
    failed: () => void seen.push('FAILED'),
  };
}

describe('one view is one call', () => {
  it('sends once and shows the answer', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    createViewLoader().open(send('day 1'), show, failed);
    await tick();
    calls[0].answer('answer 1');
    await tick();
    assert.equal(calls.length, 1);
    assert.deepEqual(seen, ['answer 1']);
  });

  it('a page drawn twice (open, close, open at once) sends once', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    const loader = createViewLoader();
    loader.open(send('first'), show, failed)();
    loader.open(send('second'), show, failed);
    await tick();
    assert.deepEqual(calls.map((call) => call.name), ['second']);
    calls[0].answer('answer');
    await tick();
    assert.deepEqual(seen, ['answer']);
  });

  it('a page that is left at once sends nothing', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    createViewLoader().open(send('day'), show, failed)();
    await tick();
    assert.equal(calls.length, 0);
    assert.deepEqual(seen, []);
  });
});

describe('only the newest view may show', () => {
  it('two answers in the wrong order: the old one never appears', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    const loader = createViewLoader();
    loader.open(send('day 1'), show, failed);
    await tick();
    loader.open(send('day 2'), show, failed);
    await tick();
    assert.equal(calls[0].signal.aborted, true);
    assert.equal(calls[1].signal.aborted, false);
    calls[1].answer('answer 2');
    await tick();
    calls[0].answer('answer 1');
    await tick();
    assert.deepEqual(seen, ['answer 2']);
  });

  it('closing an old view does not stop the new one', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    const loader = createViewLoader();
    const closeFirst = loader.open(send('day 1'), show, failed);
    loader.open(send('day 2'), show, failed);
    closeFirst();
    await tick();
    calls[0].answer('answer 2');
    await tick();
    assert.deepEqual(seen, ['answer 2']);
  });

  it('a late failure of an old view is not shown either', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    const loader = createViewLoader();
    loader.open(send('day 1'), show, failed);
    await tick();
    loader.open(send('day 2'), show, failed);
    await tick();
    calls[0].fail();
    await tick();
    assert.deepEqual(seen, []);
  });

  it('a call that breaks says so, instead of loading for ever', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    createViewLoader().open(send('day'), show, failed);
    await tick();
    calls[0].fail();
    await tick();
    assert.deepEqual(seen, ['FAILED']);
  });
});

describe('a page that is gone (left, or signed out)', () => {
  it('an answer or a failure that arrives afterwards never appears', async () => {
    const { calls, send } = slowServer();
    const { seen, show, failed } = screen();
    for (const end of ['answer', 'failure']) {
      const close = createViewLoader().open(send('day'), show, failed);
      await tick();
      close();
      const call = calls.at(-1);
      assert.equal(call?.signal.aborted, true);
      if (end === 'answer') call?.answer('client data');
      else call?.fail();
      await tick();
    }
    assert.equal(calls.length, 2);
    assert.deepEqual(seen, []);
  });
});
