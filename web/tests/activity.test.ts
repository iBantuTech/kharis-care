// Listening for activity (Task 19b, lib/activity.ts).

import assert from 'node:assert/strict';
import { afterEach, describe, it } from 'node:test';
import { setTimeout as wait } from 'node:timers/promises';

import { watchActivity } from '../lib/activity.ts';

// Also after a failure: a timer left behind would keep the run open.
const running: (() => void)[] = [];
afterEach(() => running.splice(0).forEach((stop) => stop()));

type State = 'active' | 'warn' | 'over';

function tab(state: State = 'active', everyMs = 60_000) {
  const page = new EventTarget();
  const now = { state, looks: 0, activities: 0 };
  const warnings: boolean[] = [];
  // Like a button on the page: hears an event after the watcher.
  const heard: string[] = [];
  const stop = watchActivity(
    {
      watch: () => {
        now.looks += 1;
        return now.state;
      },
      activity: () => {
        now.activities += 1;
        if (now.state === 'warn') now.state = 'active';
      },
    },
    page,
    (on) => warnings.push(on),
    everyMs,
  );
  running.push(stop);
  function send(name: string): Event {
    const event = new Event(name, { cancelable: true });
    page.dispatchEvent(event);
    return event;
  }
  const button = (name: string) => page.addEventListener(name, () => heard.push(name));
  return { now, warnings, heard, stop, send, button };
}

describe('what counts as activity', () => {
  it('a key, a click, a touch and a scroll', () => {
    const { now, send } = tab();
    const names = ['keydown', 'pointerdown', 'touchstart', 'click', 'scroll', 'submit'];
    for (const name of names) send(name);
    assert.equal(now.activities, names.length);
  });

  it('not the mouse moving, and not coming back to the tab', () => {
    const { now, send } = tab();
    for (const name of ['pointermove', 'mousemove', 'mouseover', 'focus', 'storage']) send(name);
    assert.equal(now.activities, 0);
  });
});

describe('the warning', () => {
  it('comes at the first look, and goes with a key', () => {
    const { warnings, send } = tab('warn');
    assert.deepEqual(warnings, [true]);
    send('keydown');
    assert.deepEqual(warnings, [true, false]);
  });

  it('goes at once when another tab was used', () => {
    const { now, warnings, send } = tab('warn');
    now.state = 'active';
    send('storage');
    assert.deepEqual(warnings, [true, false]);
  });

  it('comes by itself', async () => {
    const { now, warnings } = tab('active', 5);
    now.state = 'warn';
    await wait(100);
    assert.equal(warnings.at(-1), true);
  });
});

describe('when it is over', () => {
  it('the click that wakes the laptop presses nothing', () => {
    const { heard, now, send, button } = tab();
    for (const name of ['click', 'submit', 'keydown']) {
      button(name);
      now.state = 'over';
      assert.equal(send(name).defaultPrevented, true, name);
      now.state = 'active';
    }
    assert.deepEqual(heard, []);
  });

  it('before that, every click does its work', () => {
    const { heard, now, send, button } = tab();
    button('click');
    for (const state of ['active', 'warn'] as const) {
      now.state = state;
      assert.equal(send('click').defaultPrevented, false);
    }
    assert.deepEqual(heard, ['click', 'click']);
  });

  it('looks again when the tab is looked at', () => {
    const { now, send } = tab();
    const before = now.looks;
    send('focus');
    assert.equal(now.looks, before + 1);
  });
});

describe('stopping', () => {
  it('leaves no timer and no listener behind', async () => {
    const { now, send, stop } = tab('active', 5);
    stop();
    const before = { ...now };
    for (const name of ['keydown', 'click', 'scroll', 'focus', 'storage']) send(name);
    await wait(50);
    assert.deepEqual(now, before);
  });
});
