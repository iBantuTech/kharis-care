// Reading the answers of the server (Task 19b, lib/visit-view.ts).
// Fake data only.

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  type EventKind,
  visitState as phoneVisitState,
} from '../../mobile/src/lib/visits/visit-rules.ts';
import { arrivedAt, isVisitId, readDay, readVisit, visitState } from '../lib/visit-view.ts';

type Row = Record<string, unknown>;

const MINUTE = 60_000;
const NOW = Date.parse('2026-12-30T12:00:00Z');
const uuid = (n: number) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;

const AGENCY = uuid(1);
const VISIT = uuid(2);
const CLIENT = uuid(3);
const CARER = uuid(4);
const MANAGER = uuid(5);
const PHONE_1 = uuid(6);
const PHONE_2 = uuid(7);

// --- Fake answers, as the server builds them -------------------------------------

function listRow(changes: Row = {}): Row {
  return {
    visit_id: VISIT,
    client_id: CLIENT,
    client_name: 'Test Client B3',
    assigned_member_id: CARER,
    assigned_name: 'Carer B',
    planned_start: '2026-12-30T13:00:00+00:00',
    planned_end: '2026-12-30T14:00:00+00:00',
    cancelled_at: null,
    check_in_at: null,
    check_out_at: null,
    tasks_done: 1,
    tasks_not_done: 2,
    tasks_unanswered: 3,
    notes: 4,
    ...changes,
  };
}

function dayAnswer(changes: Row = {}): Row {
  return { from: '2026-12-30', days: 1, time_zone: 'Europe/London', visits: [listRow()], ...changes };
}

function recorded(n: number): Row {
  return {
    id: uuid(n),
    agency_id: AGENCY,
    visit_id: VISIT,
    membership_id: CARER,
    author_name: 'Carer B',
    occurred_at: '2026-12-30T09:00:00+00:00',
    received_at: '2026-12-30T09:00:04.123456+00:00',
    late_entry: false,
  };
}

function event(n: number, changes: Row = {}): Row {
  return {
    ...recorded(n),
    kind: 'check_in',
    latitude: 51.512345,
    longitude: -0.123456,
    accuracy_m: 12,
    location_unavailable: false,
    device_id: PHONE_1,
    location_reason: null,
    is_mock: false,
    ...changes,
  };
}

const NO_PLACE = { latitude: null, longitude: null, accuracy_m: null, location_unavailable: true };

function answer(n: number, changes: Row = {}): Row {
  return {
    ...recorded(n),
    visit_task_id: uuid(100),
    outcome: 'done',
    reason: null,
    corrects: null,
    is_current: true,
    ...changes,
  };
}

function task(n: number, changes: Row = {}): Row {
  return {
    id: uuid(n),
    agency_id: AGENCY,
    visit_id: VISIT,
    source_task_id: null,
    label: `Fake task ${n}`,
    area: 'mobilising',
    sort_order: 0,
    created_by: MANAGER,
    created_at: '2026-12-29T09:00:00+00:00',
    withdrawn_at: null,
    withdrawn_by: null,
    answers: [],
    ...changes,
  };
}

function note(n: number, changes: Row = {}): Row {
  return { ...recorded(n), body: `Fake note ${n}`, corrects: null, is_current: true, ...changes };
}

function visitAnswer(changes: Row = {}, visitChanges: Row = {}): Row {
  return {
    time_zone: 'Europe/London',
    visit: {
      id: VISIT,
      agency_id: AGENCY,
      client_id: CLIENT,
      assigned_member_id: CARER,
      assigned_name: 'Carer B',
      planned_start: '2026-12-30T09:00:00+00:00',
      planned_end: '2026-12-30T10:00:00+00:00',
      created_by: MANAGER,
      created_by_name: 'Owner B',
      created_at: '2026-12-29T09:00:00+00:00',
      cancelled_at: null,
      cancelled_by: null,
      cancelled_by_name: null,
      cancel_reason: null,
      ...visitChanges,
    },
    client: { id: CLIENT, display_name: 'Test Client B3', preferred_name: 'Bea' },
    events: [],
    tasks: [],
    notes: [],
    ...changes,
  };
}

function goodVisit(changes: Row = {}, visitChanges: Row = {}) {
  const view = readVisit(visitAnswer(changes, visitChanges), VISIT, NOW);
  assert.ok(view, 'this answer should have been accepted');
  return view;
}

// The same answer without one field.
function without(row: Row, name: string): Row {
  return Object.fromEntries(Object.entries(row).filter(([key]) => key !== name));
}

// --- The state ----------------------------------------------------------------------

describe('the state of a visit', () => {
  it('is the phone\'s answer in every combination', () => {
    const end = Date.parse('2026-12-30T10:00:00Z');
    const seen = new Set<string>();
    for (const cancelled of [false, true]) {
      for (const checkedIn of [false, true]) {
        for (const checkedOut of [false, true]) {
          for (const now of [end - 1, end, end + 1]) {
            const kinds = new Set<EventKind>();
            if (checkedIn) kinds.add('check_in');
            if (checkedOut) kinds.add('check_out');
            const plan = {
              planned_start: '2026-12-30T09:00:00Z',
              planned_end: '2026-12-30T10:00:00Z',
              cancelled_at: cancelled ? '2026-12-30T08:00:00Z' : null,
            };
            const state = visitState({ end, cancelled, checkedIn, checkedOut }, now);
            assert.equal(state, phoneVisitState(plan, kinds, now));
            seen.add(state);
          }
        }
      }
    }
    assert.equal(seen.size, 5);
  });
});

// --- The day list -----------------------------------------------------------------------

describe('the day list', () => {
  it('reads a good answer', () => {
    assert.deepEqual(readDay(dayAnswer(), '2026-12-30', NOW), {
      day: '2026-12-30',
      zone: 'Europe/London',
      visits: [
        {
          id: VISIT,
          clientName: 'Test Client B3',
          assignedName: 'Carer B',
          start: Date.parse('2026-12-30T13:00:00Z'),
          end: Date.parse('2026-12-30T14:00:00Z'),
          state: 'not_started',
          done: 1,
          notDone: 2,
          unanswered: 3,
          notes: 4,
        },
      ],
    });
  });

  it('an empty day is a good answer', () => {
    assert.deepEqual(readDay(dayAnswer({ visits: [] }), null, NOW)?.visits, []);
  });

  it('works out the state from the check-in and check-out', () => {
    const state = (changes: Row) =>
      readDay(dayAnswer({ visits: [listRow(changes)] }), null, NOW)?.visits[0].state;
    const at = '2026-12-30T11:00:00+00:00';
    assert.equal(state({ check_in_at: at }), 'checked_in');
    assert.equal(state({ check_in_at: at, check_out_at: at }), 'finished');
    assert.equal(state({ check_in_at: at, cancelled_at: at }), 'cancelled');
    assert.equal(
      state({ planned_start: '2026-12-30T10:00:00+00:00', planned_end: at }),
      'no_check_in',
    );
  });

  // The database takes any time a phone sends (audit of entry 3).
  it('a check-in or check-out in a strange year does not hide the day', () => {
    for (const strange of ['12027-01-05T09:00:00+00:00', '0044-03-15T09:00:00+00:00 BC']) {
      const visits = [
        listRow({ check_in_at: strange }),
        listRow({ visit_id: uuid(8) }),
        listRow({ visit_id: uuid(9), check_out_at: strange }),
      ];
      assert.deepEqual(
        readDay(dayAnswer({ visits }), null, NOW)?.visits.map((visit) => visit.state),
        ['checked_in', 'not_started', 'finished'],
      );
    }
  });

  it('refuses an answer about another day than the one asked for', () => {
    assert.equal(readDay(dayAnswer(), '2026-12-31', NOW), null);
  });

  it('never makes an empty list of an answer it does not understand', () => {
    const wrong: unknown[] = [
      null,
      undefined,
      [],
      {},
      '',
      dayAnswer({ visits: null }),
      dayAnswer({ visits: {} }),
      dayAnswer({ from: '2026-02-30' }),
      dayAnswer({ days: 7 }),
      dayAnswer({ time_zone: null }),
      dayAnswer({ time_zone: 'Europe/Nowhere' }),
      dayAnswer({ visits: [listRow(), null] }),
      dayAnswer({ visits: [listRow({ tasks_done: '1' })] }),
      dayAnswer({ visits: [listRow({ notes: -1 })] }),
      dayAnswer({ visits: [listRow({ client_name: null })] }),
      dayAnswer({ visits: [listRow({ planned_end: '2026-12-30T13:00:00+00:00' })] }),
      dayAnswer({ visits: [listRow({ planned_start: 'soon' })] }),
      dayAnswer({ visits: [listRow({ check_in_at: 5 })] }),
      dayAnswer({ visits: [listRow({ check_in_at: false })] }),
      dayAnswer({ visits: [listRow({ check_out_at: '' })] }),
    ];
    for (const value of wrong) assert.equal(readDay(value, null, NOW), null);
  });

  it('refuses an answer in which any field it uses is missing', () => {
    for (const name of ['from', 'days', 'time_zone', 'visits']) {
      assert.equal(readDay(without(dayAnswer(), name), null, NOW), null, name);
    }
    const unused = ['client_id', 'assigned_member_id'];
    for (const name of Object.keys(listRow()).filter((key) => !unused.includes(key))) {
      const answerWithout = dayAnswer({ visits: [without(listRow(), name)] });
      assert.equal(readDay(answerWithout, null, NOW), null, name);
    }
  });
});

// --- One visit ----------------------------------------------------------------------------

describe('one visit', () => {
  it('reads the plan', () => {
    const view = goodVisit();
    assert.equal(view.clientName, 'Test Client B3');
    assert.equal(view.preferredName, 'Bea');
    assert.equal(view.assignedName, 'Carer B');
    assert.equal(view.addedByName, 'Owner B');
    assert.equal(view.state, 'no_check_in');
    assert.equal(view.cancelled, null);
  });

  it('says when a visit was added after its planned start', () => {
    const late = (createdAt: string) => goodVisit({}, { created_at: createdAt }).addedLate;
    assert.equal(late('2026-12-29T09:00:00+00:00'), false);
    assert.equal(late('2026-12-30T09:00:00+00:00'), false); // Exactly at the start.
    assert.equal(late('2026-12-30T09:00:00.001+00:00'), true);
    assert.equal(late('2026-12-31T09:12:00+00:00'), true);
  });

  it('reads a cancelled visit', () => {
    const view = goodVisit(
      {},
      {
        cancelled_at: '2026-12-30T08:00:00+00:00',
        cancelled_by: MANAGER,
        cancelled_by_name: 'Owner B',
        cancel_reason: 'client_cancelled',
      },
    );
    assert.equal(view.state, 'cancelled');
    assert.deepEqual(view.cancelled, {
      at: Date.parse('2026-12-30T08:00:00Z'),
      byName: 'Owner B',
      reason: 'client_cancelled',
    });
  });

  it('refuses the answer for another visit', () => {
    assert.equal(readVisit(visitAnswer(), uuid(999), NOW), null);
  });

  it('refuses a damaged visit id in the address', () => {
    for (const value of ['', 'abc', `${VISIT}x`, ` ${VISIT}`, `${VISIT}\n`, null, undefined, [VISIT]]) {
      assert.equal(isVisitId(value), false, String(value));
    }
    assert.equal(isVisitId(VISIT), true);
  });

  it('refuses every answer it does not fully understand', () => {
    const wrong: Row[] = [
      { events: null },
      { events: [event(10, { kind: 'pause' })] },
      { events: [event(10), event(11)] },
      { events: [event(10, { location_unavailable: null })] },
      { events: [event(10, { latitude: null })] },
      { events: [event(10, { occurred_at: null })] },
      { events: [event(10, { device_id: 5 })] },
      { tasks: null },
      { tasks: [task(20, { answers: null })] },
      { tasks: [task(20, { label: null })] },
      { tasks: [task(20, { answers: [answer(30, { outcome: 'maybe' })] })] },
      { tasks: [task(20, { answers: [answer(30, { outcome: null })] })] },
      { tasks: [task(20, { answers: [answer(30, { outcome: 'not_done', reason: null })] })] },
      { tasks: [task(20, { answers: [answer(30, { is_current: false })] })] },
      { tasks: [task(20, { answers: [answer(30), answer(31)] })] },
      { tasks: [task(20, { answers: [without(answer(30), 'is_current')] })] },
      { notes: null },
      { notes: [note(40, { body: null })] },
      { notes: [note(40, { corrects: uuid(41) })] },
      { notes: [note(40, { is_current: false })] },
      { notes: [note(40), note(40)] },
      { client: null },
      { time_zone: '' },
    ];
    for (const changes of wrong) {
      assert.equal(readVisit(visitAnswer(changes), VISIT, NOW), null, JSON.stringify(changes));
    }
  });
});

describe('check-in and check-out', () => {
  it('keeps no coordinates and no device id', () => {
    const view = goodVisit({
      events: [event(10), event(11, { kind: 'check_out', device_id: PHONE_2 })],
    });
    const kept = JSON.stringify(view);
    for (const secret of ['51.512345', '0.123456', PHONE_1, PHONE_2, 'latitude', 'device_id']) {
      assert.equal(kept.includes(secret), false, secret);
    }
    assert.deepEqual(view.checkIn?.location, { found: true, accuracyM: 12 });
    assert.equal(view.state, 'finished');
  });

  it('says when two different phones were used, only when both are known', () => {
    const phones = (first: string | null, second: string | null) =>
      goodVisit({
        events: [
          event(10, { device_id: first }),
          event(11, { kind: 'check_out', device_id: second }),
        ],
      }).differentPhones;
    assert.equal(phones(PHONE_1, PHONE_2), true);
    assert.equal(phones(PHONE_1, PHONE_1), false);
    assert.equal(phones(PHONE_1, null), false);
    assert.equal(phones(null, null), false);
    assert.equal(goodVisit({ events: [event(10)] }).differentPhones, false);
  });

  it('keeps the reason for no location, or none from an older app', () => {
    const place = (reason: string | null) =>
      goodVisit({ events: [event(10, { ...NO_PLACE, location_reason: reason, is_mock: null })] })
        .checkIn?.location;
    assert.deepEqual(place('timed_out'), { found: false, reason: 'timed_out' });
    assert.deepEqual(place(null), { found: false, reason: null });
  });

  it('marks a test location only when the phone said so', () => {
    const mock = (value: boolean | null) =>
      goodVisit({ events: [event(10, { is_mock: value })] }).checkIn?.testLocation;
    assert.equal(mock(true), true);
    assert.equal(mock(false), false);
    assert.equal(mock(null), false);
  });

  it('reads a check-out without a check-in', () => {
    const view = goodVisit({ events: [event(11, { kind: 'check_out' })] });
    assert.equal(view.checkIn, null);
    assert.equal(view.state, 'finished');
  });
});

describe('"arrived at"', () => {
  it('shows from more than 5 minutes, in both directions', () => {
    assert.equal(arrivedAt(NOW, NOW), null);
    assert.equal(arrivedAt(NOW, NOW + 5 * MINUTE), null);
    assert.equal(arrivedAt(NOW, NOW - 5 * MINUTE), null);
    assert.equal(arrivedAt(NOW, NOW + 5 * MINUTE + 1), NOW + 5 * MINUTE + 1);
    assert.equal(arrivedAt(NOW, NOW - 5 * MINUTE - 1), NOW - 5 * MINUTE - 1);
  });

  it('is there for check-ins, answers and notes', () => {
    const late = { received_at: '2026-12-30T11:30:00+00:00' };
    const at = Date.parse('2026-12-30T11:30:00Z');
    const view = goodVisit({
      events: [event(10, late)],
      tasks: [task(20, { answers: [answer(30, late)] })],
      notes: [note(40, late)],
    });
    assert.equal(view.checkIn?.arrivedAt, at);
    assert.equal(view.taskGroups[0].tasks[0].current?.arrivedAt, at);
    assert.equal(view.notes[0].arrivedAt, at);
  });
});

describe('tasks', () => {
  it('takes the current answer from the server, also when it is not the newest', () => {
    const view = goodVisit({
      tasks: [
        task(20, {
          answers: [
            answer(31, { outcome: 'not_done', reason: 'client_declined', is_current: false }),
            answer(30),
          ],
        }),
      ],
    });
    const [found] = view.taskGroups[0].tasks;
    assert.equal(found.current?.words, 'Done');
    assert.deepEqual(
      found.earlier.map((earlier) => earlier.words),
      ['Not done: Client said no'],
    );
  });

  it('groups by care area in the order of the care plan, and keeps the server\'s order', () => {
    const view = goodVisit({
      tasks: [
        task(20, { area: 'mobilising' }),
        task(21, { area: 'a_new_area' }),
        task(22, { area: 'safe_environment' }),
        task(23, { area: 'mobilising' }),
      ],
    });
    assert.deepEqual(
      view.taskGroups.map((group) => [group.area, group.tasks.map((found) => found.id)]),
      [
        ['safe_environment', [uuid(22)]],
        ['mobilising', [uuid(20), uuid(23)]],
        ['other', [uuid(21)]],
      ],
    );
  });

  it('keeps the answer of a withdrawn task', () => {
    const withdrawn = { withdrawn_at: '2026-12-30T09:30:00+00:00', withdrawn_by: MANAGER };
    const view = goodVisit({ tasks: [task(20, { ...withdrawn, answers: [answer(30)] })] });
    const [found] = view.taskGroups[0].tasks;
    assert.equal(found.withdrawn, true);
    assert.equal(found.current?.words, 'Done');
  });

  it('a task without an answer has none', () => {
    const [found] = goodVisit({ tasks: [task(20)] }).taskGroups[0].tasks;
    assert.equal(found.current, null);
    assert.deepEqual(found.earlier, []);
  });
});

describe('notes', () => {
  const ids = (notes: { id: string }[]) => notes.map((found) => found.id);

  it('puts a chain of three corrections under the current note, newest first', () => {
    const view = goodVisit({
      notes: [
        note(43, { corrects: uuid(42) }),
        note(42, { corrects: uuid(41), is_current: false }),
        note(50),
        note(41, { corrects: uuid(40), is_current: false }),
        note(40, { is_current: false }),
      ],
    });
    assert.deepEqual(ids(view.notes), [uuid(43), uuid(50)]);
    assert.deepEqual(ids(view.notes[0].earlier), [uuid(42), uuid(41), uuid(40)]);
    assert.deepEqual(view.notes[1].earlier, []);
  });

  it('shows a note that two others correct under both', () => {
    const view = goodVisit({
      notes: [
        note(42, { corrects: uuid(40) }),
        note(41, { corrects: uuid(40) }),
        note(40, { is_current: false }),
      ],
    });
    assert.deepEqual(view.notes.map((found) => ids(found.earlier)), [[uuid(40)], [uuid(40)]]);
  });

  it('refuses a circle instead of going round for ever', () => {
    const notes = [
      note(43, { corrects: uuid(41) }),
      note(42, { corrects: uuid(41), is_current: false }),
      note(41, { corrects: uuid(42), is_current: false }),
    ];
    assert.equal(readVisit(visitAnswer({ notes }), VISIT, NOW), null);
  });

  it('keeps line breaks and signs exactly as written', () => {
    const body = 'Fake line one\n  <b>line two</b> & "more"';
    assert.equal(goodVisit({ notes: [note(40, { body })] }).notes[0].body, body);
  });
});
