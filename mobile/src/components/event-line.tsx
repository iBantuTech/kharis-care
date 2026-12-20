// Shared by the list and the visit screen (Task 17):
// - StateWord: the state of a visit, as a coloured word;
// - EventLine: one check-in or check-out: what and when, where it has got to,
//   and the reason if it was rejected.

import { Text, View } from 'react-native';

import { EVENT_STATUS_WORDS, type EventStatus, rejectedWords } from '@/lib/visits/event-words';
import { clockTime, shortDay } from '@/lib/visits/format';
import type { VisitEvent } from '@/lib/visits/use-visits';
import { VISIT_STATE_WORDS, type VisitState } from '@/lib/visits/visit-rules';

import { layout, StatusWord, type Tone, useColors } from './ui';

const STATUS_TONES: Record<EventStatus, Tone> = {
  waiting: 'waiting',
  uploaded: 'plain',
  saved: 'good',
  rejected: 'bad',
};

const STATE_TONES: Record<VisitState, Tone> = {
  not_started: 'plain',
  checked_in: 'active',
  finished: 'good',
  no_check_in: 'waiting',
  cancelled: 'plain',
};

export function StateWord({ state }: { state: VisitState }) {
  return <StatusWord text={VISIT_STATE_WORDS[state]} tone={STATE_TONES[state]} />;
}

export function EventLine({ event, showDay }: { event: VisitEvent; showDay: boolean }) {
  const colors = useColors();
  const what = event.kind === 'check_in' ? 'Checked in' : 'Checked out';
  const day = showDay && event.occurredAt !== null ? `${shortDay(event.occurredAt)}, ` : '';
  return (
    <View style={[layout.box, { borderColor: colors.border }]}>
      <Text style={[layout.big, { color: colors.text }]}>
        {what} {day}
        {clockTime(event.occurredAt)}
      </Text>
      <StatusWord text={EVENT_STATUS_WORDS[event.status]} tone={STATUS_TONES[event.status]} />
      {event.locating ? (
        <Text style={[layout.small, { color: colors.muted }]}>Finding your location…</Text>
      ) : null}
      {event.status === 'rejected' ? (
        <Text style={[layout.small, { color: colors.text }]}>
          {rejectedWords(event.kind, event.reason)}
        </Text>
      ) : null}
    </View>
  );
}
