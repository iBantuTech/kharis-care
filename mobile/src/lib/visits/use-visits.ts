// Everything the visit screens show, read from the phone's own database only
// (Task 17), so it works the same in airplane mode.
//
// A visit's state is worked out here every time from its events: the saved
// ones, those waiting, and rejected copies. It is never stored.

import { useQuery, useStatus } from '@powersync/react-native';
import { useEffect, useMemo, useState } from 'react';
import { AppState } from 'react-native';

import { type Identity, readSavedIdentity } from '@/lib/identity';
import {
  keepLastSeenNearFor,
  removeAcceptedCopies,
  unfiledEventIds,
} from '@/lib/powersync/database';

import { type EventStatus, eventStatus } from './event-words.ts';
import type { MapsTarget } from './maps.ts';
import {
  type EventKind,
  isInWindow,
  isRealPoint,
  type Point,
  readNumber,
  readTime,
  type VisitPlan,
  type VisitState,
  visitState,
} from './visit-rules.ts';

// --- Small hooks -------------------------------------------------------------------

// A slow secure store can miss the time limit: then it is read again.
const READ_AGAIN_MS = 2_000;

// Starts empty for every person: the screens close at each sign-out, and what
// an old read finds after that is not used.
export function useIdentity(): Identity | null {
  const [identity, setIdentity] = useState<Identity | null>(null);
  useEffect(() => {
    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const read = async () => {
      const saved = await readSavedIdentity();
      if (stopped) return;
      if (saved.kind === 'found') setIdentity(saved.identity);
      else if (saved.kind === 'unreadable') timer = setTimeout(() => void read(), READ_AGAIN_MS);
    };
    void read();
    return () => {
      stopped = true;
      clearTimeout(timer);
    };
  }, []);
  return identity;
}

// The time now, refreshed every half minute and when the app is opened again,
// so "Not started yet" does not stay on the screen for too long.
export function useNow(): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const tick = () => setNow(Date.now());
    const timer = setInterval(tick, 30_000);
    const subscription = AppState.addEventListener('change', (state) => {
      if (state === 'active') tick();
    });
    return () => {
      clearInterval(timer);
      subscription.remove();
    };
  }, []);
  return now;
}

// --- Reading -----------------------------------------------------------------------

type VisitSqlRow = VisitPlan &
  MapsTarget & {
    id: string;
    client_id: string | null;
    display_name: string | null;
    preferred_name: string | null;
    date_of_birth: string | null;
  };

// LEFT JOIN: a visit is shown even while its client has not arrived yet.
const VISITS_SQL = `
  SELECT v.id, v.client_id, v.planned_start, v.planned_end, v.cancelled_at,
         c.display_name, c.preferred_name, c.date_of_birth,
         c.address_line1, c.address_line2, c.town, c.postcode, c.latitude, c.longitude
    FROM visits v
    LEFT JOIN carer_client_details c ON c.id = v.client_id`;

type EventSqlRow = {
  id: string;
  visit_id: string | null;
  kind: string | null;
  occurred_at: string | null;
  received_at: string | null;
  reason_code: string | null;
  source: 'event' | 'rejected' | 'tap';
};

// Each event once: a rejected copy is shown instead of the phone's own event,
// until the server's copy arrives (someone accepted it).
const EVENTS_SQL = `
  SELECT id, visit_id, kind, occurred_at, received_at, NULL AS reason_code, 'event' AS source
    FROM visit_events
   WHERE received_at IS NOT NULL OR id NOT IN (SELECT id FROM held_events)
  UNION ALL
  SELECT id, visit_id, kind, occurred_at, NULL, reason_code, 'rejected'
    FROM held_events
   WHERE user_id = ?1
     AND id NOT IN (SELECT id FROM visit_events WHERE received_at IS NOT NULL)
  UNION ALL
  SELECT id, visit_id, kind, occurred_at, NULL, NULL, 'tap'
    FROM pending_events
   WHERE user_id = ?1`;

export type VisitEvent = {
  id: string;
  visitId: string | null;
  kind: EventKind;
  occurredAt: number | null;
  status: EventStatus;
  // Why it was rejected. Null otherwise.
  reason: string | null;
  // The phone is still looking for the location.
  locating: boolean;
};

export type Visit = VisitSqlRow & {
  start: number | null;
  end: number | null;
  // Where the client lives, if known.
  point: Point | null;
  // In the order they happened.
  events: VisitEvent[];
  kinds: ReadonlySet<EventKind>;
  state: VisitState;
};

export type VisitData = {
  // false until this phone has received the visits at least once. Never show
  // "no visits" before that.
  loaded: boolean;
  // Every visit on the phone, in order of time. The list shows those where
  // inWindow is true.
  visits: (Visit & { inWindow: boolean })[];
  // Not filed yet, and their visit is not in the list: they must be seen,
  // because they can block signing out.
  otherEvents: VisitEvent[];
};

export function useVisitData(identity: Identity | null, now: number): VisitData {
  const status = useStatus();
  const visitRows = useQuery<VisitSqlRow>(VISITS_SQL);
  const eventRows = useQuery<EventSqlRow>(EVENTS_SQL, [identity?.userId ?? '']);

  // The upload queue does not announce its changes, so it is read again
  // whenever the sync status or the events change. `rows` says for which list
  // it was read: until it fits, an event counts as waiting.
  const [queue, setQueue] = useState<{ ids: Set<string>; rows: unknown }>({
    ids: new Set(),
    rows: null,
  });
  useEffect(() => {
    let current = true;
    unfiledEventIds()
      .then(({ queued, rejected }) => {
        // A rejected one whose copy has not reached the list yet must not
        // look uploaded either.
        if (current) setQueue({ ids: new Set([...queued, ...rejected]), rows: eventRows.data });
      })
      .catch(() => {
        // Stays "waiting" until the next change.
      });
    return () => {
      current = false;
    };
  }, [status, eventRows.data]);

  // A rejected event that someone accepted is an ordinary one now.
  useEffect(() => {
    removeAcceptedCopies().catch(() => {});
  }, [eventRows.data]);

  const data = useMemo(() => {
    const byVisit = new Map<string, VisitEvent[]>();
    const all: VisitEvent[] = [];
    for (const row of eventRows.data) {
      if (row.kind !== 'check_in' && row.kind !== 'check_out') continue;
      const event: VisitEvent = {
        id: row.id,
        visitId: row.visit_id,
        kind: row.kind,
        occurredAt: readTime(row.occurred_at),
        status: eventStatus({
          receivedAt: row.received_at,
          rejected: row.source === 'rejected',
          waiting:
            row.source === 'tap' || queue.rows !== eventRows.data || queue.ids.has(row.id),
        }),
        reason: row.reason_code,
        locating: row.source === 'tap',
      };
      all.push(event);
      if (row.visit_id) byVisit.set(row.visit_id, [...(byVisit.get(row.visit_id) ?? []), event]);
    }
    // Same time ("Check in now" at a check-out saves both at once): the
    // check-in first.
    const inOrder = (a: VisitEvent, b: VisitEvent) =>
      (a.occurredAt ?? 0) - (b.occurredAt ?? 0) ||
      (a.kind === b.kind ? 0 : a.kind === 'check_in' ? -1 : 1);

    const visits = visitRows.data
      .map((row) => {
        const events = (byVisit.get(row.id) ?? []).sort(inOrder);
        const kinds = new Set(events.map((event) => event.kind));
        const point = {
          latitude: readNumber(row.latitude),
          longitude: readNumber(row.longitude),
        };
        return {
          ...row,
          start: readTime(row.planned_start),
          end: readTime(row.planned_end),
          point: isRealPoint(point) ? point : null,
          events,
          kinds,
          state: visitState(row, kinds, now),
          inWindow: isInWindow(row.planned_start, now),
        };
      })
      .sort((a, b) => (a.start ?? 0) - (b.start ?? 0) || a.id.localeCompare(b.id));

    const listed = new Set(visits.filter((visit) => visit.inWindow).map((visit) => visit.id));
    const otherEvents = all
      .filter((event) => event.status !== 'saved' && !listed.has(event.visitId ?? ''))
      .sort(inOrder);
    return { visits, otherEvents };
  }, [visitRows.data, eventRows.data, queue, now]);

  return {
    ...data,
    loaded: identity !== null && !visitRows.isLoading && !eventRows.isLoading && !!status.hasSynced,
  };
}

// "Last seen near" is kept only for visits in the list. Used by the list
// screen, once the visits are known.
export function useForgetOldMarks({ loaded, visits }: VisitData): void {
  const ids = visits
    .filter((visit) => visit.inWindow)
    .map((visit) => visit.id)
    .join(',');
  useEffect(() => {
    if (loaded) keepLastSeenNearFor(ids ? ids.split(',') : []).catch(() => {});
  }, [loaded, ids]);
}
