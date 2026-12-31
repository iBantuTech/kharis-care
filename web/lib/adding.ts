// The visits that this tab is adding or has just added (Task 19b).
//
// They belong to the whole app, not to the form: whoever leaves the form while
// a visit is on its way must still learn what became of it. The panel above
// every page shows them (components/adding-panel.tsx).
//
// In memory only: gone with a reload or a sign-out. Never sends by itself, and
// never twice. (A browser can: web/docs/manager-screens.md.)
//
// No React here. Tested in web/tests/adding.test.ts.

import type { AddResult } from './call-result.ts';
import type { ManagerApi, NewVisit } from './manager-api.ts';
import { MESSAGES } from './words.ts';

export type Sent = {
  number: number;
  // The whole plan in words, and the day in whose list it belongs.
  plan: string;
  day: string;
  state: 'sending' | AddResult['kind'];
  words: string;
};

export type Adding = {
  // Newest first. Another list after every change, the same one until then.
  list(): readonly Sent[];
  // For React. Returns "stop".
  listen(listener: () => void): () => void;
  // The same visit while it is still on its way: not sent again.
  // null: this tab is on its way to the start address.
  send(visit: NewVisit, plan: string, day: string): Promise<AddResult['kind'] | null>;
  close(number: number): void;
};

export function createAdding(api: Pick<ManagerApi, 'addVisit'>): Adding {
  let all: readonly Sent[] = [];
  let last = 0;
  const listeners = new Set<() => void>();
  const running = new Map<string, Promise<AddResult['kind'] | null>>();

  function become(next: readonly Sent[]): void {
    all = next;
    for (const listener of listeners) listener();
  }

  async function sendOne(visit: NewVisit, plan: string, day: string) {
    last += 1;
    const number = last;
    // Older good news goes: a day's visits are added one after the other, and the
    // results would cover the form. The rest stays until somebody closes it.
    const open = all.filter((one) => one.state !== 'added');
    become([{ number, plan, day, state: 'sending', words: MESSAGES.sending }, ...open]);
    let result: AddResult | null;
    try {
      result = await api.addVisit(visit);
    } catch {
      // The error goes nowhere: it could quote what was sent.
      result = { kind: 'unknown', words: MESSAGES.addUnknown };
    }
    if (result === null) return null;
    const { kind } = result;
    const words = result.kind === 'added' ? MESSAGES.added : result.words;
    become(all.map((one) => (one.number === number ? { ...one, state: kind, words } : one)));
    return kind;
  }

  return {
    list: () => all,
    listen(listener) {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    send(visit, plan, day) {
      const key = JSON.stringify([visit.clientId, visit.memberId, visit.start, visit.end]);
      const same = running.get(key);
      if (same) return same;
      const result = sendOne(visit, plan, day).finally(() => running.delete(key));
      running.set(key, result);
      return result;
    },
    // One that is still on its way stays: its result must be seen.
    close: (number) =>
      become(all.filter((one) => one.number !== number || one.state === 'sending')),
  };
}
