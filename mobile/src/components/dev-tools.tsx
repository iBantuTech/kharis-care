// DEVELOPMENT BUILDS ONLY (Task 10, the five sync tests).
//
// Loaded by app/index.tsx and notes-screen.tsx with require() inside a
// __DEV__ check, so a production bundle never contains this file. It lives in components/, not
// app/, because every file in app/ becomes a screen, even in production.
//
// It helps run two sync tests on one phone:
// - T2a (repeated upload): "Upload the next note twice" turns on the
//   connector's "lost answer" switch, only while nothing is waiting to
//   upload. The panel shows the switch's real state (on, used, skipped)
//   and cancels it when it closes.
// - T3 (corrections): each note shows its short id, what it corrects, and a
//   "Correct this note" button. The saving itself is done by the notes
//   screen, through the normal saveNote() and its save gate.
//
// Rejected-note tests (Task 13b): two buttons save a fake note the server
// cannot file, through the normal saveNote(), so the Rejected display can be
// shown without deactivating anyone.
//
// Writes no other data and logs nothing itself, except the one fake console
// line in the Sentry tests below.
//
// Sentry tests (Task 12): five buttons that make errors on purpose, to
// prove the alert email arrives and that lib/sentry.ts masks what it must.
// Every value in them is made up.

import * as Sentry from '@sentry/react-native';
import { router } from 'expo-router';
import { useEffect, useRef, useState } from 'react';
import { Pressable, StyleSheet, Text, useColorScheme, View } from 'react-native';

import {
  devArmLostAnswer,
  devCancelLostAnswer,
  type DevLostAnswerState,
  devWatchLostAnswer,
} from '@/lib/powersync/connector';
import { getCachedIdentity } from '@/lib/identity';
import { saveNote, waitingUploadCount } from '@/lib/powersync/database';
import { devAreRenewalsFailing, devFailRenewals } from '@/lib/supabase';
import { devLocationProviderName, devUseAndroidLocation } from '@/lib/visits/location';

function shortId(id: string): string {
  return id.slice(0, 8);
}

// On the visits screen (Task 17): the way to the notes screen, and a switch
// that makes this phone find its location without Google services, as the
// Huawei does. Since Task 14b also a switch that makes every renewal of the
// sign-in fail, to test "Sign in again". Both last until the app closes.
export function DevVisitTools() {
  const dark = useColorScheme() === 'dark';
  const text = dark ? '#f2f2f2' : '#111111';
  const [provider, setProvider] = useState(devLocationProviderName);
  const withoutGoogle = provider === 'Android';
  const [renewalsFail, setRenewalsFail] = useState(devAreRenewalsFailing);

  function switchLocation() {
    devUseAndroidLocation(!withoutGoogle);
    setProvider(devLocationProviderName());
  }

  function switchRenewals() {
    devFailRenewals(!renewalsFail);
    setRenewalsFail(devAreRenewalsFailing());
  }

  return (
    <View style={styles.panel}>
      <Text style={[styles.heading, { color: text }]}>
        Developer tools (development builds only)
      </Text>
      <Pressable
        onPress={() => router.push('/dev-notes')}
        accessibilityRole="button"
        style={({ pressed }) => [styles.button, pressed && styles.dimmed]}>
        <Text style={styles.buttonText}>Open My notes</Text>
      </Pressable>
      <Text style={[styles.info, { color: text }]}>Location from: {provider}</Text>
      <Pressable
        onPress={switchLocation}
        accessibilityRole="button"
        style={({ pressed }) => [styles.button, pressed && styles.dimmed]}>
        <Text style={styles.buttonText}>
          {withoutGoogle ? 'Use Google location again' : 'Find location without Google'}
        </Text>
      </Pressable>
      <Text style={[styles.info, { color: text }]}>
        Renewing the sign-in: {renewalsFail ? 'fails on purpose' : 'normal'}
      </Text>
      <Pressable
        onPress={switchRenewals}
        accessibilityRole="button"
        style={({ pressed }) => [styles.button, pressed && styles.dimmed]}>
        <Text style={styles.buttonText}>
          {renewalsFail ? 'Let renewals work again' : 'Make renewals fail'}
        </Text>
      </Pressable>
    </View>
  );
}

export function DevPanel() {
  const dark = useColorScheme() === 'dark';
  const text = dark ? '#f2f2f2' : '#111111';
  // The switch's real state, from the connector.
  const [state, setState] = useState<DevLostAnswerState>('off');
  const [notice, setNotice] = useState<string | null>(null);
  // The latest arm request. Each tap takes a new number; Cancel and closing
  // the panel move it on, so an older tap still counting the queue can
  // never arm the switch afterwards.
  const armRequest = useRef(0);

  function cancel() {
    armRequest.current++;
    devCancelLostAnswer();
  }

  // Follow the switch; when the panel closes (sign-out), cancel it so it
  // cannot carry into another session.
  useEffect(() => {
    const stop = devWatchLostAnswer(setState);
    const requests = armRequest;
    return () => {
      requests.current++;
      stop();
      devCancelLostAnswer();
    };
  }, []);

  // Arms only while nothing is waiting to upload, so the next batch is the
  // next note the tester adds. Only the latest request may arm.
  async function arm() {
    const mine = ++armRequest.current;
    setNotice(null);
    const waiting = await waitingUploadCount().catch(() => -1);
    if (mine !== armRequest.current) return;
    if (waiting !== 0) {
      setNotice('Wait until all notes have uploaded, then try again.');
      return;
    }
    devArmLostAnswer();
  }

  const on = state === 'on';

  return (
    <View style={styles.panel}>
      <Text style={[styles.heading, { color: text }]}>
        Developer tools (development builds only)
      </Text>
      <Pressable
        onPress={arm}
        disabled={on}
        accessibilityRole="button"
        accessibilityState={{ disabled: on }}
        style={({ pressed }) => [styles.button, (on || pressed) && styles.dimmed]}>
        <Text style={styles.buttonText}>Upload the next note twice</Text>
      </Pressable>
      {notice ? <Text style={[styles.info, { color: text }]}>{notice}</Text> : null}
      {on ? (
        <>
          <Text style={[styles.info, { color: text }]}>
            On: the next note you add will be uploaded, then sent again. Watch the Metro terminal.
          </Text>
          <Pressable
            onPress={cancel}
            accessibilityRole="button"
            style={({ pressed }) => [styles.smallButton, pressed && styles.dimmed]}>
            <Text style={styles.smallButtonText}>Cancel</Text>
          </Pressable>
        </>
      ) : null}
      {state === 'used' ? (
        <Text style={[styles.info, { color: text }]}>
          Used: the note was stored, then kept in the queue to be sent again. The Metro line
          &apos;duplicate … counted as done&apos; shows the repeat.
        </Text>
      ) : null}
      {state === 'skipped' ? (
        <Text style={[styles.info, { color: text }]}>
          Skipped: nothing was simulated, because that upload was not a new store (it was
          already on the server, or it was rejected). Metro shows which.
        </Text>
      ) : null}
      <RejectedNoteTests />
      <SentryTests />
    </View>
  );
}

// The server allows 200 characters in a note, and 4,096 bytes in a record.
// The second note is padded with spaces so it stays short on the screen.
const INVALID_NOTE = 'DEV-invalid '.padEnd(201, 'x');
const TOO_LARGE_NOTE = 'DEV-too-large '.padEnd(5000, ' ') + '.';

function RejectedNoteTests() {
  const dark = useColorScheme() === 'dark';
  const text = dark ? '#f2f2f2' : '#111111';
  const [notice, setNotice] = useState<string | null>(null);

  async function add(note: string) {
    setNotice(null);
    try {
      const identity = await getCachedIdentity();
      if (!identity) throw new Error('no identity');
      await saveNote({ agencyId: identity.agencyId, membershipId: identity.membershipId, note });
      setNotice('Test note added. Look at the top of the list.');
    } catch {
      setNotice('The test note could not be added.');
    }
  }

  const buttons: [string, string][] = [
    ['Add a note the server will hold', INVALID_NOTE],
    ['Add a note the server will refuse (blocks sign-out)', TOO_LARGE_NOTE],
  ];

  return (
    <View style={styles.extras}>
      <Text style={[styles.heading, { color: text }]}>Rejected-note tests</Text>
      {buttons.map(([label, note]) => (
        <Pressable
          key={label}
          onPress={() => add(note)}
          accessibilityRole="button"
          style={({ pressed }) => [styles.smallButton, pressed && styles.dimmed]}>
          <Text style={styles.smallButtonText}>{label}</Text>
        </Pressable>
      ))}
      <Text style={[styles.info, { color: text }]}>
        The second note stays only on this phone. The only way to remove it is to clear the
        app&apos;s data.
      </Text>
      {notice ? <Text style={[styles.info, { color: text }]}>{notice}</Text> : null}
    </View>
  );
}

// FAKE values only. In Sentry each must appear masked: [email], [token],
// Bearer [token], [filtered], the link without its query, [ni], [row].
const FAKE_DATA_MESSAGE =
  'Kharis test error with fake data: ' +
  'email test.person@test.local, ' +
  'jwt eyJhbGciOiJub25lIn0.eyJzdWIiOiJmYWtlIn0.ZmFrZQ, ' +
  'Bearer fakebearer123, ' +
  'access_token=fake-value-1, ' +
  'link https://example.test/callback?access_token=fake-123, ' +
  'NI QQ 12 34 56 C, ' +
  'Failing row contains (fake note text)';

// Throws while drawing, so the error boundary in app/_layout.tsx reports
// it and shows its fallback screen.
function CrashWhileDrawing(): never {
  throw new Error('Kharis test error (mobile, render)');
}

function SentryTests() {
  const dark = useColorScheme() === 'dark';
  const text = dark ? '#f2f2f2' : '#111111';
  const [sent, setSent] = useState<string | null>(null);
  const [crash, setCrash] = useState(false);

  function sendPlain() {
    const id = Sentry.captureException(new Error('Kharis test error (mobile)'));
    setSent(`Sent plain test error, event id ${id}`);
  }

  function sendFakeData() {
    // Must NOT reach Sentry: console breadcrumbs are dropped.
    console.log('FAKE-CONSOLE-MARKER fake note text that must not reach Sentry');
    const id = Sentry.captureException(new Error(FAKE_DATA_MESSAGE));
    setSent(`Sent fake-data test error, event id ${id}`);
  }

  function throwUnhandled() {
    setSent(null);
    // Outside React's own handling, so the app's global error catcher
    // gets it, like a real bug. Development shows the red screen.
    setTimeout(() => {
      throw new Error('Kharis test error (mobile, unhandled)');
    }, 0);
  }

  function crashNative() {
    // Closes the app at once; the report is sent on the next start.
    Sentry.nativeCrash();
  }

  const buttons: [string, () => void][] = [
    ['Send a test error', sendPlain],
    ['Send a test error with fake personal data', sendFakeData],
    ['Throw an unhandled error', throwUnhandled],
    ['Crash while drawing', () => setCrash(true)],
    ['Native crash (closes the app)', crashNative],
  ];

  return (
    <View style={styles.extras}>
      <Text style={[styles.heading, { color: text }]}>Sentry tests</Text>
      {buttons.map(([label, onPress]) => (
        <Pressable
          key={label}
          onPress={onPress}
          accessibilityRole="button"
          style={({ pressed }) => [styles.smallButton, pressed && styles.dimmed]}>
          <Text style={styles.smallButtonText}>{label}</Text>
        </Pressable>
      ))}
      {sent ? <Text style={[styles.info, { color: text }]}>{sent}</Text> : null}
      {crash ? <CrashWhileDrawing /> : null}
    </View>
  );
}

export function DevNoteExtras(props: {
  id: string;
  corrects: string | null;
  canCorrect: boolean;
  onCorrect: (id: string) => void;
}) {
  const dark = useColorScheme() === 'dark';
  const muted = dark ? '#bbbbbb' : '#555555';
  const { id, corrects, canCorrect, onCorrect } = props;

  return (
    <View style={styles.extras}>
      <Text style={[styles.info, { color: muted }]}>id {shortId(id)}</Text>
      {corrects ? (
        <Text style={[styles.info, { color: muted }]}>Correction of {shortId(corrects)}</Text>
      ) : null}
      <Pressable
        onPress={() => onCorrect(id)}
        disabled={!canCorrect}
        accessibilityRole="button"
        accessibilityState={{ disabled: !canCorrect }}
        style={({ pressed }) => [styles.smallButton, (!canCorrect || pressed) && styles.dimmed]}>
        <Text style={styles.smallButtonText}>Correct this note</Text>
      </Pressable>
    </View>
  );
}

const styles = StyleSheet.create({
  panel: {
    borderWidth: 2,
    borderStyle: 'dashed',
    borderColor: '#b06000',
    borderRadius: 8,
    padding: 12,
    gap: 8,
    marginTop: 12,
  },
  heading: { fontSize: 17, fontWeight: '700' },
  info: { fontSize: 15 },
  button: {
    minHeight: 48,
    borderRadius: 8,
    backgroundColor: '#b06000',
    alignItems: 'center',
    justifyContent: 'center',
  },
  buttonText: { color: '#ffffff', fontSize: 18, fontWeight: '700' },
  extras: { gap: 4, marginTop: 4 },
  smallButton: {
    alignSelf: 'flex-start',
    minHeight: 40,
    paddingHorizontal: 12,
    borderRadius: 6,
    backgroundColor: '#b06000',
    justifyContent: 'center',
  },
  smallButtonText: { color: '#ffffff', fontSize: 15, fontWeight: '600' },
  dimmed: { opacity: 0.5 },
});
