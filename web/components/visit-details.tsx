'use client';

// One visit (Task 19b): the plan, check-in and check-out, the tasks and the
// notes. Every opening is one line in the log.
//
// Everything a person typed is shown as plain text. No coordinates and no
// device ids: lib/visit-view.ts drops them.

import Link from 'next/link';
import { useSearchParams } from 'next/navigation';
import { type ReactNode, useCallback } from 'react';

import { dayAddress, dayInAddress } from '@/lib/addresses';
import { clockBeside, dayIn, isRealDay, longDay, timeRange } from '@/lib/dates';
import {
  type Answer,
  isVisitId,
  type VisitEvent,
  type VisitNote,
  type VisitTask,
  type VisitView,
} from '@/lib/visit-view';
import {
  AREA_WORDS,
  arrivedWords,
  byWords,
  cancelReasonWords,
  earlierWords,
  locationWords,
  MESSAGES,
  noLocationWords,
  VISIT_STATE_WORDS,
} from '@/lib/words';

import { useSession } from './session-gate';
import { LINK, PageBody } from './ui';
import { useView } from './use-view';
import { RefreshButton, ViewStatus } from './view-status';

export function VisitDetails({ id }: { id: string }) {
  const { api } = useSession();
  const { view, refresh } = useView(
    useCallback((stop: AbortSignal) => api.readVisit(id, stop), [api, id]),
  );

  // The list the manager came from; else the day of the visit; else today.
  const from = dayInAddress(useSearchParams().toString());
  const own = view.kind === 'data' ? dayIn(view.data.start, view.data.zone) : null;

  return (
    <PageBody>
      <div className="mb-4 flex flex-wrap items-center justify-between gap-3">
        <Link
          href={dayAddress(isRealDay(from) ? from : own)}
          prefetch={false}
          className={LINK}
        >
          Back to the list
        </Link>
        <RefreshButton loading={view.kind === 'loading'} refresh={refresh} />
      </div>
      <h1 className="mb-2 text-2xl font-semibold wrap-anywhere">
        {view.kind === 'data' ? view.data.clientName : 'Visit'}
      </h1>
      <ViewStatus view={view} refresh={isVisitId(id) ? refresh : null} />
      {view.kind === 'data' && <Details visit={view.data} />}
    </PageBody>
  );
}

// "09:05", with its date when that is not the day of the visit.
type When = (ms: number) => string;

function Details({ visit }: { visit: VisitView }) {
  const { zone, cancelled } = visit;
  const day = dayIn(visit.start, zone);
  const when: When = (ms) => clockBeside(ms, zone, day);
  const overnight = dayIn(visit.end, zone) !== day;
  const times = timeRange(visit.start, visit.end, zone);

  return (
    <>
      <dl className="grid gap-x-6 gap-y-2 sm:grid-cols-[10rem_1fr]">
        <Line name="State">
          <span className="font-semibold">{VISIT_STATE_WORDS[visit.state]}</span>
        </Line>
        {cancelled && (
          <Line name="Cancelled">
            {cancelReasonWords(cancelled.reason)}
            <Small>{byWords(cancelled.byName, when(cancelled.at))}</Small>
          </Line>
        )}
        <Line name="Planned">{overnight ? times : `${longDay(day)}, ${times}`}</Line>
        {visit.preferredName && <Line name="Preferred name">{visit.preferredName}</Line>}
        <Line name="Assigned to">{visit.assignedName ?? MESSAGES.noName}</Line>
        {/* Today a visit is given to somebody in the moment it is added. If it
            can be given to another person later, these are two different things. */}
        <Line name="Assigned by">{visit.addedByName ?? MESSAGES.noName}</Line>
        <Line name="Assigned at">
          {when(visit.addedAt)}
          {visit.addedLate && <Small>{MESSAGES.addedLate}</Small>}
        </Line>
        <Line name="Check-in">
          <Event event={visit.checkIn} when={when} />
        </Line>
        <Line name="Check-out">
          <Event event={visit.checkOut} when={when} />
          {visit.differentPhones && <Small>{MESSAGES.twoPhones}</Small>}
        </Line>
      </dl>

      <h2 className="mt-8 mb-2 text-xl font-semibold">Tasks</h2>
      {visit.taskGroups.length === 0 && <p>No tasks</p>}
      {visit.taskGroups.map(({ area, tasks }) => (
        <section key={area} className="mb-4">
          <h3 className="font-semibold">{AREA_WORDS[area]}</h3>
          <ul>
            {tasks.map((task) => (
              <Task key={task.id} task={task} when={when} />
            ))}
          </ul>
        </section>
      ))}

      <h2 className="mt-8 mb-2 text-xl font-semibold">Notes</h2>
      {visit.notes.length === 0 && <p>No notes</p>}
      <ul>
        {visit.notes.map((note) => (
          <Note key={note.id} note={note} when={when} />
        ))}
      </ul>
    </>
  );
}

function Line({ name, children }: { name: string; children: ReactNode }) {
  return (
    <>
      <dt className="text-gray-700">{name}</dt>
      <dd className="mb-2 wrap-anywhere sm:mb-0">{children}</dd>
    </>
  );
}

// Quiet, on a line of its own. Not smaller: 16 px is the least.
function Small({ children }: { children: ReactNode }) {
  return <span className="block text-gray-700">{children}</span>;
}

// Who and when, and what is unusual about it.
function Recorded({ of, when }: { of: Omit<Answer, 'id' | 'words'>; when: When }) {
  return (
    <>
      <Small>{byWords(of.authorName, when(of.at))}</Small>
      {of.arrivedAt !== null && <Small>{arrivedWords(when(of.arrivedAt))}</Small>}
      {of.lateEntry && <Small>{MESSAGES.lateEntry}</Small>}
    </>
  );
}

function Event({ event, when }: { event: VisitEvent | null; when: When }) {
  if (!event) return MESSAGES.notRecorded;
  const { location } = event;
  return (
    <>
      {when(event.at)}
      <Small>{event.authorName ?? MESSAGES.noName}</Small>
      {event.arrivedAt !== null && <Small>{arrivedWords(when(event.arrivedAt))}</Small>}
      <Small>
        {location.found ? locationWords(location.accuracyM) : noLocationWords(location.reason)}
      </Small>
      {event.testLocation && <Small>{MESSAGES.testLocation}</Small>}
      {event.lateEntry && <Small>{MESSAGES.lateEntry}</Small>}
    </>
  );
}

const ITEM = 'border-b border-gray-300 py-3 wrap-anywhere';

function Task({ task, when }: { task: VisitTask; when: When }) {
  const { current, earlier } = task;
  return (
    <li className={ITEM}>
      {task.label}
      {task.withdrawn && <Small>{MESSAGES.noLongerNeeded}</Small>}
      {current ? (
        <>
          <span className="block font-semibold">{current.words}</span>
          <Recorded of={current} when={when} />
        </>
      ) : (
        // A task that was withdrawn needs no answer.
        !task.withdrawn && <span className="block font-semibold">{MESSAGES.notAnswered}</span>
      )}
      <Earlier count={earlier.length} what="answer">
        {earlier.map((answer) => (
          <li key={answer.id} className="mt-2">
            {answer.words}
            <Recorded of={answer} when={when} />
          </li>
        ))}
      </Earlier>
    </li>
  );
}

function Note({ note, when }: { note: VisitNote; when: When }) {
  return (
    <li className={ITEM}>
      <p className="whitespace-pre-wrap">{note.body}</p>
      <Recorded of={note} when={when} />
      <Earlier count={note.earlier.length} what="version">
        {note.earlier.map((version) => (
          <li key={version.id} className="mt-2">
            <p className="whitespace-pre-wrap">{version.body}</p>
            <Recorded of={version} when={when} />
          </li>
        ))}
      </Earlier>
    </li>
  );
}

// Folded away. The browser's own piece, so it works with the keyboard and a
// screen reader.
function Earlier({
  count,
  what,
  children,
}: {
  count: number;
  what: 'answer' | 'version';
  children: ReactNode;
}) {
  if (count === 0) return null;
  return (
    <details className="mt-1">
      <summary className="cursor-pointer text-blue-800">{earlierWords(count, what)}</summary>
      <ul className="border-l-2 border-gray-300 pl-4">{children}</ul>
    </details>
  );
}
