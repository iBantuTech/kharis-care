'use client';

// What every view shows above its data (Task 19b): loading, the time of the
// last update, or what went wrong.

import { clockIn } from '@/lib/dates';
import { updatedWords } from '@/lib/words';

import { Button, Problem } from './ui';
import type { View } from './use-view';

// refresh: null when asking again cannot help.
export function ViewStatus({
  view,
  refresh,
}: {
  view: View<{ zone: string }>;
  refresh: (() => void) | null;
}) {
  return (
    <div className="mb-4">
      <p role="status">
        {view.kind === 'loading' && 'Loading...'}
        {view.kind === 'data' && updatedWords(clockIn(view.at, view.data.zone), view.data.zone)}
      </p>
      <Problem>{view.kind === 'problem' && view.words}</Problem>
      {view.kind === 'problem' && refresh && (
        <div className="mt-4">
          <Button onClick={refresh}>Try again</Button>
        </div>
      )}
    </div>
  );
}

// Not "disabled" while it runs: then the keyboard would lose its place.
export function RefreshButton({ loading, refresh }: { loading: boolean; refresh: () => void }) {
  return (
    <Button
      look="quiet"
      aria-disabled={loading}
      onClick={() => {
        if (!loading) refresh();
      }}
    >
      Refresh
    </Button>
  );
}
