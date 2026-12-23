// One visit (Task 17): who, where and when, and the Check in and Check out
// buttons. Read from the phone's own database only, so it works the same in
// airplane mode.
//
// Nothing here ever stops a carer. Every question has a way to go on, and a
// missing location is never in the way. A tap is saved at once; the location
// is looked for afterwards (lib/visits/record-event.ts).
// Since Task 18c: the visit's tasks and the carer's notes, under the buttons
// (components/task-list.tsx, components/notes-section.tsx).
// Nothing on this screen is logged: no name, address, position, task label or
// note.

import { router, useFocusEffect, useLocalSearchParams } from 'expo-router';
import { useCallback, useEffect, useRef, useState } from 'react';
import {
  Alert,
  AppState,
  KeyboardAvoidingView,
  Linking,
  Platform,
  ScrollView,
  StyleSheet,
  Text,
  View,
} from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

import { EventLine, StateWord } from '@/components/event-line';
import { LocationLine } from '@/components/location-line';
import { NotesSection } from '@/components/notes-section';
import { SyncStatus } from '@/components/sync-panel';
import { TaskList } from '@/components/task-list';
import { Button, layout, Notice, ScreenHeader, useColors } from '@/components/ui';
import type { Identity } from '@/lib/identity';
import { SavingClosedError } from '@/lib/powersync/database';
import { LOCATION_CHECK_EVERY_MS } from '@/lib/visits/constants';
import { birthDate, dayName, daysFromToday, shortDay, timeRange } from '@/lib/visits/format';
import { mapsLink } from '@/lib/visits/maps';
import { lookWhereWeAre, markIfNear, recordTap } from '@/lib/visits/record-event';
import { useVisitRecords } from '@/lib/visits/use-visit-records';
import { useIdentity, useNow, useVisitData, type Visit } from '@/lib/visits/use-visits';
import {
  asksToCheckInFirst,
  CHECK_IN_FIRST_NO,
  CHECK_IN_FIRST_QUESTION,
  CHECK_IN_FIRST_YES,
  type EventKind,
  offersLateCheckIn,
} from '@/lib/visits/visit-rules';

// Visits already asked "You have not checked in. Check in now?" while the app
// is open (the owner's decision, 2026-12-22). A restart may ask once more.
const askedToCheckIn = new Set<string>();

// The time of a tap or a finished save. Outside the screen, so React's lint
// rule does not take it for a value read while drawing.
function timeNow(): number {
  return Date.now();
}

export default function VisitScreen() {
  const colors = useColors();
  const { id } = useLocalSearchParams<{ id: string }>();
  const identity = useIdentity();
  const now = useNow();
  const { loaded, visits } = useVisitData(identity, now);
  const visit = visits.find((one) => one.id === id);

  return (
    <SafeAreaView style={[layout.screen, { backgroundColor: colors.background }]}>
      {/* The note box must stay above the keyboard (as on the sign-in screen). */}
      <KeyboardAvoidingView style={styles.flex} behavior="padding">
        <ScrollView contentContainerStyle={layout.content} keyboardShouldPersistTaps="handled">
          <ScreenHeader
            title={visit?.display_name ?? 'Visit'}
            onBack={() => (router.canGoBack() ? router.back() : router.replace('/'))}
          />
          {visit && identity && loaded ? (
            <VisitDetails visit={visit} identity={identity} now={now} />
          ) : (
            <Text style={[layout.text, { color: colors.text }]}>
              {loaded ? 'This visit is no longer on this phone.' : 'Loading your visits'}
            </Text>
          )}
          <SyncStatus identity={identity} />
        </ScrollView>
      </KeyboardAvoidingView>
    </SafeAreaView>
  );
}

function VisitDetails({ visit, identity, now }: { visit: Visit; identity: Identity; now: number }) {
  const colors = useColors();
  const [problem, setProblem] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  // Goes up by one when a task's "Add a note" is tapped.
  const [noteRequest, setNoteRequest] = useState(0);
  const records = useVisitRecords(visit.id, identity);
  // The newest visit, for code that runs after a save has finished: sync may
  // have cancelled it or brought a check-in meanwhile (CodeRabbit, 2026-12-23).
  const latestVisit = useRef(visit);
  useEffect(() => {
    latestVisit.current = visit;
  }, [visit]);
  // False once the carer has left this visit: a save that finishes later must
  // not ask about a visit they are no longer looking at (CodeRabbit, 2026-12-24).
  const stillOpen = useRef(false);
  useEffect(() => {
    stillOpen.current = true;
    return () => {
      stillOpen.current = false;
    };
  }, []);
  useNearMarks(visit, identity);

  const checkedIn = visit.kinds.has('check_in');
  const checkedOut = visit.kinds.has('check_out');
  const cancelled = visit.cancelled_at !== null;
  // The last check-out is still looking for its location.
  const checkOutUnfinished = visit.events.some(
    (event) => event.kind === 'check_out' && event.locating,
  );
  // Planned for a day that is not today (a visit over midnight has two days).
  const otherDay =
    visit.start !== null &&
    (daysFromToday(visit.start, now) > 0 || daysFromToday(visit.end ?? visit.start, now) < 0);
  const plannedFor = `This visit is planned for ${shortDay(visit.start ?? now)}.`;

  // Saves one or two taps, in one step. again: send another one of the same kind.
  async function record(kinds: EventKind[], again = false) {
    if (saving) return;
    setSaving(true);
    setProblem(null);
    try {
      const saved = await recordTap({ identity, visitId: visit.id, kinds, client: visit.point, again });
      // "Check in now" is refused when a check-in arrived a moment before
      // (from sync, or another tap): still save the check-out, which is what
      // the carer asked for (CodeRabbit, 2026-12-21).
      if (!saved && kinds.length > 1) {
        await recordTap({ identity, visitId: visit.id, kinds: ['check_out'], client: visit.point });
      }
    } catch (e) {
      setProblem(
        e instanceof SavingClosedError
          ? e.message
          : 'This could not be saved on the phone. Please try again. If it happens again, tell your manager.',
      );
    } finally {
      setSaving(false);
    }
  }

  // Asks first only when the tap may be a mistake: a check-in cannot be
  // taken back. The carer can always go on. Takes the visit to judge, so a
  // later tap can pass the newest one (CodeRabbit, 2026-12-24).
  function askThenCheckIn(v: Visit) {
    const at = timeNow();
    const vOtherDay =
      v.start !== null &&
      (daysFromToday(v.start, at) > 0 || daysFromToday(v.end ?? v.start, at) < 0);
    const question =
      v.cancelled_at !== null
        ? 'This visit was cancelled. Check in anyway?'
        : vOtherDay
          ? `This visit is planned for ${shortDay(v.start ?? at)}. Check in anyway?`
          : null;
    if (!question) return void record(['check_in']);
    Alert.alert('Check in', question, [
      { text: 'Go back', style: 'cancel' },
      { text: 'Check in anyway', onPress: () => record(['check_in']) },
    ]);
  }

  function checkIn() {
    askThenCheckIn(visit);
  }

  function checkOut() {
    if (checkedIn) return void record(['check_out']);
    const question = 'You have not checked in. Check in now?';
    Alert.alert('Check out', otherDay ? `${plannedFor} ${question}` : question, [
      { text: 'Go back', style: 'cancel' },
      { text: 'Check out without checking in', onPress: () => record(['check_out']) },
      { text: 'Check in now', onPress: () => record(['check_in', 'check_out']) },
    ]);
  }

  // For a check-out tapped by mistake, or made too early on another phone:
  // without this the real time could not be recorded (the owner's finding,
  // 2026-12-20). The first one stays; a manager decides about this one.
  function checkOutAgain() {
    Alert.alert(
      'Check out again',
      'This visit already has a check-out. Send another one? Your manager will decide.',
      [
        { text: 'Go back', style: 'cancel' },
        { text: 'Send another', onPress: () => record(['check_out'], true) },
      ],
    );
  }

  // After an answer or a note was saved (Task 18c). Asks, never guesses: the
  // check-in is the carer's own tap, now, with the location as usual.
  function afterRecord() {
    if (!stillOpen.current) return;
    const newest = latestVisit.current;
    if (askedToCheckIn.has(newest.id) || !asksToCheckInFirst(newest, newest.kinds, timeNow())) {
      return;
    }
    askedToCheckIn.add(newest.id);
    Alert.alert('Check in', CHECK_IN_FIRST_QUESTION, [
      { text: CHECK_IN_FIRST_NO, style: 'cancel' },
      { text: CHECK_IN_FIRST_YES, onPress: checkInFromQuestion },
    ]);
  }

  // "Check in now" judges the visit as it is at the tap: it may have been
  // cancelled, checked in elsewhere, or the day may have changed while the
  // question was open. The saved answer or note is never touched.
  function checkInFromQuestion() {
    if (!stillOpen.current) return;
    const newest = latestVisit.current;
    if (newest.kinds.has('check_in') || newest.kinds.has('check_out')) return;
    askThenCheckIn(newest);
  }

  function openMaps() {
    const link = mapsLink(visit, Platform.OS === 'ios' ? 'ios' : 'android');
    if (!link) return;
    setProblem(null);
    // The error repeats the address: it must go nowhere.
    Linking.openURL(link).catch(() =>
      setProblem('No maps app could be opened on this phone.'),
    );
  }

  const text = [layout.text, { color: colors.text }];
  const born = birthDate(visit.date_of_birth);
  const address = [visit.address_line1, visit.address_line2, visit.town, visit.postcode].filter(
    Boolean,
  );

  return (
    <>
      <Text style={[layout.big, { color: colors.text }]}>
        {visit.start === null ? '' : `${dayName(visit.start, now)}, `}
        {timeRange(visit.start, visit.end)}
      </Text>
      <StateWord state={visit.state} />
      {cancelled ? <Notice text="This visit was cancelled" /> : null}

      {visit.events.map((event) => (
        <EventLine
          key={event.id}
          event={event}
          showDay={
            visit.start === null ||
            event.occurredAt === null ||
            daysFromToday(event.occurredAt, visit.start) !== 0
          }
        />
      ))}

      {problem ? <Notice kind="problem" text={problem} /> : null}
      {checkedOut ? null : <LocationLine ask />}
      {offersLateCheckIn(visit, visit.kinds, now) ? (
        <Text style={text}>Not checked in. Check in now?</Text>
      ) : null}
      {checkedIn || checkedOut ? null : (
        <Button label="Check in" onPress={checkIn} disabled={saving} />
      )}
      {checkedOut || (cancelled && !checkedIn) ? null : (
        <Button
          label="Check out"
          kind={checkedIn ? 'primary' : 'secondary'}
          onPress={checkOut}
          disabled={saving}
        />
      )}
      {checkedOut && !checkOutUnfinished ? (
        <Button
          label="Check out again"
          kind="secondary"
          onPress={checkOutAgain}
          disabled={saving}
        />
      ) : null}

      <TaskList
        identity={identity}
        visitId={visit.id}
        groups={records.groups}
        onSaved={afterRecord}
        onAddNote={() => setNoteRequest((count) => count + 1)}
      />
      <NotesSection
        identity={identity}
        visitId={visit.id}
        loaded={records.loaded}
        notes={records.notes}
        draft={records.draft}
        now={now}
        openRequest={noteRequest}
        onSaved={afterRecord}
      />

      <Text accessibilityRole="header" style={[layout.section, { color: colors.text }]}>
        Client
      </Text>
      <View style={[layout.box, { borderColor: colors.border }]}>
        {visit.display_name === null ? (
          <Text style={text}>Client details not on this phone yet</Text>
        ) : (
          <>
            <Text style={[layout.big, { color: colors.text }]}>{visit.display_name}</Text>
            {visit.preferred_name ? (
              <Text style={text}>Likes to be called {visit.preferred_name}</Text>
            ) : null}
            {born ? <Text style={text}>Born {born}</Text> : null}
            {address.map((line, index) => (
              <Text key={index} style={text}>
                {line}
              </Text>
            ))}
          </>
        )}
      </View>
      {mapsLink(visit, 'android') ? (
        <Button kind="secondary" label="Open in Maps" onPress={openMaps} />
      ) : null}
    </>
  );
}

// "Last seen near": while the carer is checked in and has this screen open,
// looks at most every 5 minutes whether the phone is near the client, and
// keeps the time (never the place) on this phone. Never in the background.
function useNearMarks(visit: Visit, identity: Identity) {
  const { id } = visit;
  const { userId } = identity;
  const open = visit.kinds.has('check_in') && !visit.kinds.has('check_out');
  const checkedInAt = visit.events.find((event) => event.kind === 'check_in')?.occurredAt ?? 0;
  const latitude = visit.point?.latitude ?? null;
  const longitude = visit.point?.longitude ?? null;

  useFocusEffect(
    useCallback(() => {
      if (!open || latitude === null || longitude === null) return;
      const look = async () => {
        if (AppState.currentState !== 'active') return;
        // The check-in itself has just looked.
        if (Math.abs(Date.now() - checkedInAt) < LOCATION_CHECK_EVERY_MS) return;
        const fix = await lookWhereWeAre('visit_open');
        await markIfNear(fix, { latitude, longitude }, id, userId);
      };
      void look();
      // Asks every minute; lookWhereWeAre() keeps to once in 5 minutes.
      const timer = setInterval(look, 60_000);
      return () => clearInterval(timer);
    }, [open, latitude, longitude, checkedInAt, id, userId]),
  );
}

const styles = StyleSheet.create({
  flex: { flex: 1 },
});
