// "Check out now?" (Task 17): a reminder for a carer who left without
// checking out. Draws nothing itself; app/_layout.tsx keeps it running while
// someone is signed in.
//
// Each time the app is opened it looks for a visit that is checked in, not
// checked out, and more than 30 minutes past its planned end. Only then does
// it look where the phone is, once. It asks only when the phone is surely
// more than 500 m from the client. No location, or still near: it says
// nothing. It never checks anyone out by itself and never guesses a time.

import { useEffect, useRef, useState } from 'react';
import { Alert, AppState } from 'react-native';

import type { Identity } from '@/lib/identity';
import { timeRange } from '@/lib/visits/format';
import { lookWhereWeAre, markIfNear, recordTap } from '@/lib/visits/record-event';
import { useIdentity, useNow, useVisitData, type Visit } from '@/lib/visits/use-visits';
import { isAwayFrom, isCheckOutOverdue, isInWindow } from '@/lib/visits/visit-rules';

// One question at a time, also when this component is drawn afresh.
let busy = false;

const isOverdue = (visit: Visit) =>
  visit.point !== null &&
  isInWindow(visit.planned_start, Date.now()) &&
  isCheckOutOverdue(visit, visit.kinds, Date.now());

// True when the carer chooses "Check out now".
function ask(visit: Visit): Promise<boolean> {
  return new Promise((resolve) => {
    Alert.alert(
      'Check out now?',
      `You are still checked in to ${visit.display_name ?? 'a visit'} ` +
        `(${timeRange(visit.start, visit.end)}). You seem to have left. ` +
        'Your check-out time will be the time now.',
      [
        { text: 'Not now', style: 'cancel', onPress: () => resolve(false) },
        { text: 'Check out now', onPress: () => resolve(true) },
      ],
      { cancelable: false },
    );
  });
}

export function CheckOutPrompt() {
  const identity = useIdentity();
  const { loaded, visits } = useVisitData(identity, useNow());

  // The newest visits, for the code that waits for a location or an answer.
  // null once this component is gone (signed out).
  const latest = useRef<Visit[] | null>(null);
  useEffect(() => {
    latest.current = visits;
    return () => {
      latest.current = null;
    };
  }, [visits]);

  // Counts how often the app was opened: the start, and every return from
  // the background. A question from the phone on top of the app is neither.
  const [openings, setOpenings] = useState(1);
  useEffect(() => {
    let wasInBackground = false;
    const subscription = AppState.addEventListener('change', (state) => {
      if (state === 'background') wasInBackground = true;
      if (state === 'active' && wasInBackground) {
        wasInBackground = false;
        setOpenings((count) => count + 1);
      }
    });
    return () => subscription.remove();
  }, []);

  const handled = useRef(0);
  useEffect(() => {
    if (!identity || !loaded || handled.current === openings) return;
    handled.current = openings;
    void checkOnce(identity, () => latest.current);
  }, [identity, loaded, openings]);

  return null;
}

async function checkOnce(identity: Identity, read: () => Visit[] | null): Promise<void> {
  if (busy) return;
  busy = true;
  try {
    const overdue = (read() ?? []).filter(isOverdue);
    if (overdue.length === 0) return;
    const fix = await lookWhereWeAre('check_out_prompt');
    if (!fix) return;

    for (const { id, point } of overdue) {
      if (!point) continue;
      await markIfNear(fix, point, id, identity.userId);
      if (!isAwayFrom(fix, point)) continue;
      // Read again: the carer may have checked out, or signed out, or left
      // the app, while the phone was looking.
      const visit = read()?.find((other) => other.id === id);
      if (!visit || !isOverdue(visit) || AppState.currentState !== 'active') continue;
      if (!(await ask(visit)) || read() === null) continue;
      await recordTap({ identity, visitId: id, kinds: ['check_out'], client: point });
    }
  } catch {
    Alert.alert('Not checked out', 'Your check-out could not be saved. Please open the visit and try again.');
  } finally {
    busy = false;
  }
}
