'use client';

// What became of the visits that were added, above every page (Task 19b). It
// stays at the top of the window until it is closed. lib/adding.ts keeps them.

import Link from 'next/link';
import { usePathname, useSearchParams } from 'next/navigation';
import { useSyncExternalStore } from 'react';

import { dayAddress, dayInAddress } from '@/lib/addresses';
import type { Adding, Sent } from '@/lib/adding';
import { MESSAGES } from '@/lib/words';

import { Button, LINK } from './ui';

// The words say it; the colour only helps.
const LOOKS: Record<Sent['state'], string> = {
  sending: 'border-gray-500 bg-gray-50',
  added: 'border-green-800 bg-green-50',
  not_added: 'border-red-800 bg-red-50',
  unknown: 'border-amber-700 bg-amber-100',
};

const NOTHING: readonly Sent[] = [];

export function AddingPanel({ adding }: { adding: Adding }) {
  const all = useSyncExternalStore(adding.listen, adding.list, () => NOTHING);
  // Always there, so that a screen reader reads a new result out. At most a
  // third of the window: the page below must stay usable.
  return (
    <div role="status" className="sticky top-0 z-40 max-h-[33vh] overflow-y-auto">
      {all.map((sent) => (
        <Result key={sent.number} sent={sent} close={() => adding.close(sent.number)} />
      ))}
    </div>
  );
}

function Result({ sent, close }: { sent: Sent; close: () => void }) {
  const onList = usePathname() === '/';
  const shownDay = dayInAddress(useSearchParams().toString());
  const onThatDay = onList && shownDay === sent.day;
  return (
    <div className={`border-b-2 px-6 py-3 wrap-anywhere ${LOOKS[sent.state]}`}>
      <p className="font-semibold">{sent.words}</p>
      <p>{sent.plan}</p>
      {sent.state !== 'sending' && (
        <div className="mt-2 flex flex-wrap items-center gap-4">
          {sent.state !== 'not_added' &&
            // A link to the page that is already open would ask nothing new.
            (onThatDay ? (
              <span>{MESSAGES.pressRefresh}</span>
            ) : (
              <Link href={dayAddress(sent.day)} prefetch={false} className={LINK}>
                Open that day
              </Link>
            ))}
          <Button look="quiet" onClick={close}>
            Close
          </Button>
        </div>
      )}
    </div>
  );
}
