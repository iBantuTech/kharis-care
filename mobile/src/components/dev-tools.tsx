// DEVELOPMENT BUILDS ONLY (Task 10, the five sync tests).
//
// Loaded by app/index.tsx with require() inside `if (__DEV__)`, so a
// production bundle never contains this file. It lives in components/, not
// app/, because every file in app/ becomes a screen, even in production.
//
// It helps run two sync tests on one phone:
// - T2a (repeated upload): "Upload the next note twice" turns on the
//   connector's "lose the next answer" switch.
// - T3 (corrections): each note shows its short id, what it corrects, and a
//   "Correct this note" button. The saving itself is done by the notes
//   screen, through the normal saveNote() and its save gate.
//
// Writes no data and logs nothing itself.

import { useState } from 'react';
import { Pressable, StyleSheet, Text, useColorScheme, View } from 'react-native';

import { devLoseNextUploadAnswer } from '@/lib/powersync/connector';

function shortId(id: string): string {
  return id.slice(0, 8);
}

export function DevPanel() {
  const dark = useColorScheme() === 'dark';
  const text = dark ? '#f2f2f2' : '#111111';
  const [armed, setArmed] = useState(false);

  function arm() {
    devLoseNextUploadAnswer();
    setArmed(true);
  }

  return (
    <View style={styles.panel}>
      <Text style={[styles.heading, { color: text }]}>
        Developer tools (development builds only)
      </Text>
      <Pressable
        onPress={arm}
        accessibilityRole="button"
        style={({ pressed }) => [styles.button, pressed && styles.dimmed]}>
        <Text style={styles.buttonText}>Upload the next note twice</Text>
      </Pressable>
      {armed ? (
        <Text style={[styles.info, { color: text }]}>
          On: the next note you add will be uploaded, then sent again. Watch the Metro terminal.
        </Text>
      ) : null}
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
