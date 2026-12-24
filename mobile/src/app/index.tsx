// The carer's day (Task 17): every visit from 2 days back to 7 days forward,
// each with a word for its state. Read from the phone's own database only, so
// it looks the same in airplane mode.
//
// Order: what the carer is checked in to now, today's visits, the upcoming
// ones, then the earlier days. The upcoming ones are folded away until the
// carer taps Show, so nobody opens the wrong day by mistake (the owner's
// idea, 2026-12-19). Since Task 18c a visit's word also counts its task
// answers and notes, and "Other records" lists unsent answers and notes too.
// Nothing on this screen is logged.

import { router } from 'expo-router';
import { useState } from 'react';
import { SectionList, StyleSheet, Text, View } from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';

import { EventLine, StateWord } from '@/components/event-line';
import { LocationLine } from '@/components/location-line';
import { SignOut, SyncStatus } from '@/components/sync-panel';
import { Button, layout, Row, ScreenHeader, StatusWord, useColors } from '@/components/ui';
import { EVENT_STATUS_WORDS, type EventStatus, rejectedRecordWords } from '@/lib/visits/event-words';
import { clockTime, dayName, daysFromToday, shortDay, timeRange } from '@/lib/visits/format';
import { type OtherRecord, useRecordProblems } from '@/lib/visits/use-visit-records';
import {
  useForgetOldMarks,
  useIdentity,
  useNow,
  useVisitData,
  type Visit,
} from '@/lib/visits/use-visits';

// Development builds only: see components/dev-tools.tsx.
const devTools: typeof import('@/components/dev-tools') | null = __DEV__
  ? // require() inside the __DEV__ check keeps the tools out of production.
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    require('@/components/dev-tools')
  : null;

type Section = { key: string; title: string; data: Visit[] };

// Which day a visit belongs to: 0 is today. One that runs over midnight
// belongs to today on both days.
function dayOf(visit: Visit, now: number): number {
  const first = daysFromToday(visit.start ?? now, now);
  const last = daysFromToday(visit.end ?? visit.start ?? now, now);
  return first < 0 && last >= 0 ? 0 : first;
}

function intoSections(visits: Visit[], now: number, showUpcoming: boolean): Section[] {
  const open: Visit[] = [];
  const days = new Map<number, Visit[]>();
  for (const visit of visits) {
    if (visit.kinds.has('check_in') && !visit.kinds.has('check_out')) open.push(visit);
    else days.set(dayOf(visit, now), [...(days.get(dayOf(visit, now)) ?? []), visit]);
  }
  const daySections = (wanted: (day: number) => boolean) =>
    [...days]
      .filter(([day]) => wanted(day))
      // Nearest to today first.
      .sort(([a], [b]) => Math.abs(a) - Math.abs(b))
      .map(([day, data]) => ({
        key: String(day),
        title: dayName(data[0].start ?? now, now),
        data,
      }));

  const today = days.get(0) ?? [];
  const upcoming = daySections((day) => day > 0);
  const sections: Section[] = [];
  if (open.length) sections.push({ key: 'open', title: 'Checked in now', data: open });
  if (today.length) sections.push({ key: 'today', title: "Today's visits", data: today });
  if (upcoming.length) {
    const count = upcoming.reduce((sum, section) => sum + section.data.length, 0);
    // Only a heading, with the Show or Hide button.
    sections.push({ key: 'upcoming', title: `Upcoming visits (${count})`, data: [] });
    if (showUpcoming) sections.push(...upcoming);
  }
  return [...sections, ...daySections((day) => day < 0)];
}

export default function TodayScreen() {
  const colors = useColors();
  const identity = useIdentity();
  const now = useNow();
  const data = useVisitData(identity, now);
  const problems = useRecordProblems(identity);
  useForgetOldMarks(data);

  const [showUpcoming, setShowUpcoming] = useState(false);
  const listed = data.visits.filter((visit) => visit.inWindow);
  const nothingAhead = !listed.some((visit) => dayOf(visit, now) >= 0);
  const nothingToday = !listed.some((visit) => dayOf(visit, now) === 0);
  const listedIds = new Set(listed.map((visit) => visit.id));
  const otherRecords = problems.unsaved.filter((record) => !listedIds.has(record.visitId ?? ''));
  const anyOther = data.otherEvents.length > 0 || otherRecords.length > 0;

  return (
    <SafeAreaView style={[layout.screen, { backgroundColor: colors.background }]}>
      <SectionList
        sections={data.loaded ? intoSections(listed, now, showUpcoming) : []}
        keyExtractor={(visit) => visit.id}
        contentContainerStyle={layout.content}
        stickySectionHeadersEnabled={false}
        ListHeaderComponent={
          <View style={styles.group}>
            <ScreenHeader title="My visits" />
            <SyncStatus identity={identity} />
            <LocationLine />
            {!data.loaded ? (
              <Text style={[layout.text, { color: colors.text }]}>Loading your visits</Text>
            ) : nothingToday ? (
              <Text style={[layout.text, { color: colors.text }]}>
                {nothingAhead ? 'No visits in the next 7 days' : 'No visits today'}
              </Text>
            ) : null}
          </View>
        }
        renderSectionHeader={({ section }) => (
          <View style={styles.group}>
            <Text accessibilityRole="header" style={[layout.section, { color: colors.text }]}>
              {section.title}
            </Text>
            {section.key === 'upcoming' ? (
              <Button
                kind="secondary"
                label={showUpcoming ? 'Hide upcoming visits' : 'Show upcoming visits'}
                onPress={() => setShowUpcoming((shown) => !shown)}
              />
            ) : null}
          </View>
        )}
        renderItem={({ item, section }) => (
          <VisitRow
            visit={item}
            recordProblem={problems.byVisit.get(item.id) ?? null}
            // Not under a day heading, so the row says the day itself.
            day={section.key === 'open' ? dayName(item.start ?? now, now) : null}
          />
        )}
        ListFooterComponent={
          <View style={styles.group}>
            {anyOther ? (
              <>
                <Text accessibilityRole="header" style={[layout.section, { color: colors.text }]}>
                  Other records
                </Text>
                <Text style={[layout.small, { color: colors.muted }]}>
                  Records for visits that are not in this list.
                </Text>
                {data.otherEvents.map((event) => (
                  <EventLine key={event.id} event={event} showDay />
                ))}
                {otherRecords.map((record) => (
                  <OtherRecordLine key={record.id} record={record} />
                ))}
              </>
            ) : null}
            <Text style={[layout.small, { color: colors.muted }]}>
              Times are in this phone&apos;s time zone.
            </Text>
            <SignOut identity={identity} />
            {devTools ? <devTools.DevVisitTools /> : null}
          </View>
        }
      />
    </SafeAreaView>
  );
}

function VisitRow({
  visit,
  day,
  recordProblem,
}: {
  visit: Visit;
  day: string | null;
  // The worst word among the visit's answers and notes (Task 18c).
  recordProblem: 'rejected' | 'waiting' | null;
}) {
  const colors = useColors();
  const eventProblem =
    visit.events.find((event) => event.status === 'rejected')?.status ??
    visit.events.find((event) => event.status === 'waiting')?.status ??
    null;
  // Rejected before waiting, whichever kind of record it is.
  const problem =
    eventProblem === 'rejected' || recordProblem === 'rejected'
      ? 'rejected'
      : (eventProblem ?? recordProblem);
  const time = timeRange(visit.start, visit.end);
  return (
    <Row
      grey={visit.cancelled_at !== null}
      onPress={() => router.push({ pathname: '/visit/[id]', params: { id: visit.id } })}>
      <Text style={[layout.big, { color: colors.text }]}>{day ? `${day}, ${time}` : time}</Text>
      <Text style={[layout.text, { color: colors.text }]}>
        {visit.display_name ?? 'Client details not on this phone yet'}
      </Text>
      {visit.town ? (
        <Text style={[layout.small, { color: colors.muted }]}>{visit.town}</Text>
      ) : null}
      <View style={layout.words}>
        <StateWord state={visit.state} />
        {problem ? (
          <StatusWord
            text={EVENT_STATUS_WORDS[problem]}
            tone={problem === 'rejected' ? 'bad' : 'waiting'}
          />
        ) : null}
      </View>
    </Row>
  );
}

const RECORD_TONES: Record<EventStatus, 'waiting' | 'plain' | 'good' | 'bad'> = {
  waiting: 'waiting',
  uploaded: 'plain',
  saved: 'good',
  rejected: 'bad',
};

// An unsent task answer or note whose visit is not in the list (Task 18c).
// Never the label, the answer or the words: only what it is and when.
function OtherRecordLine({ record }: { record: OtherRecord }) {
  const colors = useColors();
  const when =
    record.occurredAt === null
      ? '--:--'
      : `${shortDay(record.occurredAt)}, ${clockTime(record.occurredAt)}`;
  return (
    <View style={[layout.box, { borderColor: colors.border }]}>
      <Text style={[layout.big, { color: colors.text }]}>
        {record.what === 'answer' ? 'Task answer' : 'Note'} {when}
      </Text>
      <StatusWord text={EVENT_STATUS_WORDS[record.status]} tone={RECORD_TONES[record.status]} />
      {record.status === 'rejected' ? (
        <Text style={[layout.small, { color: colors.text }]}>
          {rejectedRecordWords(record.what, record.rejectedReason)}
        </Text>
      ) : null}
    </View>
  );
}

const styles = StyleSheet.create({
  group: { gap: 12 },
});
