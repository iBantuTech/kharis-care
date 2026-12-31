'use client';

// The visits of one day (Task 19b). The day is in the address, so a reload of
// the browser keeps it. Without one, the server chooses today: the agency's
// day, not the laptop's.

import Link from 'next/link';
import { useSearchParams } from 'next/navigation';
import { useCallback } from 'react';

import { addVisitAddress, dayAddress, dayInAddress, visitAddress } from '@/lib/addresses';
import { addDays, isRealDay, longDay, timeRange } from '@/lib/dates';
import type { DayView, DayVisit } from '@/lib/visit-view';
import { MESSAGES, notesWords, tasksWords, VISIT_STATE_WORDS } from '@/lib/words';

import { useSession } from './session-gate';
import { Button, LINK, PageBody } from './ui';
import { useView } from './use-view';
import { RefreshButton, ViewStatus } from './view-status';

export function DayList() {
  const { api } = useSession();
  const asked = dayInAddress(useSearchParams().toString());
  const { view, refresh } = useView(
    useCallback((stop: AbortSignal) => api.readDay(asked, stop), [api, asked]),
  );

  const loading = view.kind === 'loading';
  // The day in the address, or the one the server chose. null: not known.
  const day = asked === null ? (view.kind === 'data' ? view.data.day : null) : asked;
  const known = isRealDay(day) ? day : null;

  // The address changes at once, the screen a moment later. Reading the address
  // makes "Next day" pressed twice quickly go two days on.
  function move(count: number) {
    const from = dayInAddress(window.location.search) ?? known;
    if (isRealDay(from)) window.history.pushState(null, '', dayAddress(addDays(from, count)));
  }

  function today() {
    if (dayInAddress(window.location.search) !== null) {
      window.history.pushState(null, '', dayAddress(null));
    } else if (!loading) {
      // Already there, but the day may have changed at midnight.
      refresh();
    }
  }

  return (
    <PageBody>
      <h1 className="text-2xl font-semibold">{known === null ? 'Visits' : longDay(known)}</h1>
      <div className="my-4 flex flex-wrap items-center gap-3">
        <Button look="quiet" disabled={known === null} onClick={() => move(-1)}>
          Previous day
        </Button>
        <Button look="quiet" onClick={today}>
          Today
        </Button>
        <Button look="quiet" disabled={known === null} onClick={() => move(1)}>
          Next day
        </Button>
        <Link href={addVisitAddress(known)} prefetch={false} className={LINK}>
          Add a visit
        </Link>
        <span className="ml-auto">
          <RefreshButton loading={loading} refresh={refresh} />
        </span>
      </div>
      {/* A wrong day stays wrong: "Today" is the way on. */}
      <ViewStatus view={view} refresh={asked === null || known !== null ? refresh : null} />
      {view.kind === 'data' && <Visits {...view.data} />}
    </PageBody>
  );
}

function Visits({ day, visits, zone }: DayView) {
  if (visits.length === 0) return <p>{MESSAGES.noVisits}</p>;
  return (
    <div className="overflow-x-auto">
      <table className="w-full border-collapse text-left">
        <thead>
          <tr className="border-b-2 border-gray-500">
            {['Time', 'Client', 'Assigned to', 'State', 'Tasks', 'Notes'].map((name) => (
              <th key={name} scope="col" className="py-2 pr-4 font-semibold">
                {name}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {visits.map((visit) => (
            <Row key={visit.id} visit={visit} day={day} zone={zone} />
          ))}
        </tbody>
      </table>
    </div>
  );
}

const CELL = 'py-3 pr-4 align-top';

function Row({ visit, day, zone }: { visit: DayVisit; day: string; zone: string }) {
  const times = timeRange(visit.start, visit.end, zone);
  return (
    <tr className="border-b border-gray-300">
      <td className={CELL}>{times}</td>
      <th scope="row" className={`${CELL} font-normal`}>
        {/* No loading in advance: opening a visit is one line in the log. */}
        <Link
          href={visitAddress(visit.id, day)}
          prefetch={false}
          className={LINK}
        >
          {visit.clientName}
          {/* For a screen reader: a client can have several visits. */}
          <span className="sr-only">, {times}</span>
        </Link>
      </th>
      <td className={CELL}>{visit.assignedName ?? MESSAGES.noName}</td>
      <td className={`${CELL} ${visit.state === 'no_check_in' ? 'font-semibold' : ''}`}>
        {VISIT_STATE_WORDS[visit.state]}
      </td>
      <td className={CELL}>{tasksWords(visit.done, visit.notDone, visit.unanswered)}</td>
      <td className={CELL}>{notesWords(visit.notes)}</td>
    </tr>
  );
}
