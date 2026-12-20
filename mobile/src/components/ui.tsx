// The small shared kit for the real screens (Task 17): colours, a screen
// header, a button, a row, a status word and a notice. Plain React Native
// styles on purpose, no styling library (the owner's decision, 2026-12-17).
//
// Rules for every part: touch targets of at least 48 (here 56), text of at
// least 16, strong contrast in light and dark, and a word beside every colour,
// because not everyone can tell the colours apart.

import type { ReactNode } from 'react';
import { Pressable, StyleSheet, Text, useColorScheme, View } from 'react-native';

const light = {
  background: '#ffffff',
  text: '#111111',
  muted: '#555555',
  border: '#888888',
  cancelled: '#e9e9e9',
  action: '#1f5fbf',
  onAction: '#ffffff',
};
const dark: typeof light = {
  background: '#000000',
  text: '#f2f2f2',
  muted: '#bbbbbb',
  border: '#777777',
  cancelled: '#262626',
  action: '#8ab4ff',
  onAction: '#000000',
};

export function useColors() {
  return useColorScheme() === 'dark' ? dark : light;
}

export function ScreenHeader({ title, onBack }: { title: string; onBack?: () => void }) {
  const colors = useColors();
  return (
    <View>
      {onBack ? (
        <Pressable onPress={onBack} accessibilityRole="button" style={styles.back}>
          <Text style={[styles.backText, { color: colors.action }]}>‹ Back</Text>
        </Pressable>
      ) : null}
      <Text accessibilityRole="header" style={[styles.title, { color: colors.text }]}>
        {title}
      </Text>
    </View>
  );
}

// primary: filled. secondary: an outline, for the less usual choice.
export function Button(props: {
  label: string;
  onPress: () => void;
  kind?: 'primary' | 'secondary';
  disabled?: boolean;
}) {
  const colors = useColors();
  const { label, onPress, kind = 'primary', disabled = false } = props;
  const filled = kind === 'primary';
  return (
    <Pressable
      onPress={onPress}
      disabled={disabled}
      accessibilityRole="button"
      accessibilityState={{ disabled }}
      style={({ pressed }) => [
        styles.button,
        { borderColor: colors.action, backgroundColor: filled ? colors.action : 'transparent' },
        (disabled || pressed) && styles.dimmed,
      ]}>
      <Text style={[styles.buttonText, { color: filled ? colors.onAction : colors.action }]}>
        {label}
      </Text>
    </Pressable>
  );
}

// A row of a list that can be tapped. grey: a cancelled visit. A grey
// background, never faded text: it must stay easy to read (CodeRabbit,
// 2026-12-20).
export function Row(props: { onPress: () => void; grey?: boolean; children: ReactNode }) {
  const colors = useColors();
  return (
    <Pressable
      onPress={props.onPress}
      accessibilityRole="button"
      style={({ pressed }) => [
        styles.row,
        { borderColor: colors.border },
        props.grey && { backgroundColor: colors.cancelled },
        pressed && styles.dimmed,
      ]}>
      {props.children}
    </Pressable>
  );
}

export type Tone = 'plain' | 'active' | 'good' | 'waiting' | 'bad';

// The same colours in light and dark: each has its own background.
const tones: Record<Tone, { backgroundColor: string; color: string }> = {
  plain: { backgroundColor: '#e6e6e6', color: '#333333' },
  active: { backgroundColor: '#dbe8ff', color: '#123f85' },
  good: { backgroundColor: '#dff3e4', color: '#145a2a' },
  waiting: { backgroundColor: '#fff4d6', color: '#5c4400' },
  bad: { backgroundColor: '#b3261e', color: '#ffffff' },
};

export function StatusWord({ text, tone }: { text: string; tone: Tone }) {
  return <Text style={[styles.word, tones[tone]]}>{text}</Text>;
}

// A message across the screen, with an optional button under it.
export function Notice(props: {
  text: string;
  kind?: 'info' | 'problem';
  action?: { label: string; onPress: () => void };
}) {
  const problem = props.kind === 'problem';
  const tone = problem ? { backgroundColor: '#fde2e2', color: '#8a1111' } : tones.waiting;
  return (
    <View style={[styles.notice, { backgroundColor: tone.backgroundColor }]}>
      <Text
        accessibilityRole={problem ? 'alert' : undefined}
        style={[styles.noticeText, { color: tone.color }]}>
        {props.text}
      </Text>
      {props.action ? (
        <Pressable
          onPress={props.action.onPress}
          accessibilityRole="button"
          style={({ pressed }) => [
            styles.noticeButton,
            { borderColor: tone.color },
            pressed && styles.dimmed,
          ]}>
          <Text style={[styles.noticeButtonText, { color: tone.color }]}>{props.action.label}</Text>
        </Pressable>
      ) : null}
    </View>
  );
}

// Shared by the screens, so every screen has the same edges and text sizes.
export const layout = StyleSheet.create({
  screen: { flex: 1 },
  content: {
    paddingHorizontal: 20,
    paddingVertical: 16,
    gap: 12,
    width: '100%',
    maxWidth: 560,
    alignSelf: 'center',
  },
  box: { borderWidth: 1, borderRadius: 8, padding: 12, gap: 6 },
  words: { flexDirection: 'row', flexWrap: 'wrap', gap: 8 },
  section: { fontSize: 20, fontWeight: '700', marginTop: 12 },
  big: { fontSize: 20, fontWeight: '700' },
  text: { fontSize: 18 },
  small: { fontSize: 16 },
});

const styles = StyleSheet.create({
  back: { minHeight: 48, justifyContent: 'center', alignSelf: 'flex-start', paddingRight: 24 },
  backText: { fontSize: 18, fontWeight: '600' },
  title: { fontSize: 30, fontWeight: '700' },
  button: {
    minHeight: 56,
    borderRadius: 8,
    borderWidth: 2,
    paddingHorizontal: 16,
    alignItems: 'center',
    justifyContent: 'center',
  },
  buttonText: { fontSize: 20, fontWeight: '700', textAlign: 'center' },
  row: { borderWidth: 1, borderRadius: 8, padding: 14, gap: 6, minHeight: 56 },
  dimmed: { opacity: 0.5 },
  word: {
    alignSelf: 'flex-start',
    fontSize: 16,
    fontWeight: '600',
    paddingHorizontal: 8,
    paddingVertical: 2,
    borderRadius: 4,
    overflow: 'hidden',
  },
  notice: { borderRadius: 8, padding: 12, gap: 8 },
  noticeText: { fontSize: 17 },
  noticeButton: {
    alignSelf: 'flex-start',
    minHeight: 48,
    borderWidth: 2,
    borderRadius: 8,
    paddingHorizontal: 16,
    justifyContent: 'center',
  },
  noticeButtonText: { fontSize: 17, fontWeight: '700' },
});
