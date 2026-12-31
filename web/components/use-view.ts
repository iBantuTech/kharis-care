'use client';

// One view on the screen (Task 19b): asks when it opens and when "Refresh" or
// "Try again" is pressed, never by itself. lib/view-loader.ts makes sure that
// this is one call.
//
// While a new answer is on its way, and after a failure, the old one is not
// shown: it could be taken for the new one.

import { useEffect, useState } from 'react';

import type { ReadResult } from '@/lib/call-result';
import { createViewLoader } from '@/lib/view-loader';
import { MESSAGES } from '@/lib/words';

export type View<T> =
  | { kind: 'loading' }
  // at: when the answer arrived.
  | { kind: 'data'; data: T; at: number }
  | { kind: 'problem'; words: string };

type Send<T> = (stop: AbortSignal) => Promise<ReadResult<T> | null>;

// send: from useCallback. Another function is another view, so it asks again.
export function useView<T>(send: Send<T>): { view: View<T>; refresh: () => void } {
  const [loader] = useState(createViewLoader);
  const [round, setRound] = useState(0);
  // Kept with what was asked, so that it never stands under another question.
  const [answer, setAnswer] = useState<{ send: Send<T>; round: number; view: View<T> } | null>(null);

  useEffect(() => {
    const show = (view: View<T>) => setAnswer({ send, round, view });
    return loader.open(
      send,
      (result) => {
        // null: this tab is leaving.
        if (result === null) return;
        show(
          result.kind === 'data'
            ? { kind: 'data', data: result.data, at: Date.now() }
            : { kind: 'problem', words: result.words },
        );
      },
      () => show({ kind: 'problem', words: MESSAGES.readFailed }),
    );
  }, [loader, send, round]);

  const fits = answer !== null && answer.send === send && answer.round === round;
  return {
    view: fits ? answer.view : { kind: 'loading' },
    refresh: () => setRound((last) => last + 1),
  };
}
