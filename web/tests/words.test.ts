// The words on the manager screens (Task 19b, lib/words.ts).
//
// Two things are checked against their real source, read only:
// - the words a manager and a carer both see, against the phone's own files;
// - the refusals, against the migrations that raise them.
// So a change over there turns this test red until the web follows.

import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { describe, it } from 'node:test';

import { LOCATION_REASONS } from '../../mobile/src/lib/visits/location-reason.ts';
import * as phoneTasks from '../../mobile/src/lib/visits/task-rules.ts';
import { VISIT_STATE_WORDS as PHONE_STATE_WORDS } from '../../mobile/src/lib/visits/visit-rules.ts';
import {
  ADD_VISIT_REFUSALS,
  addVisitRefusalWords,
  answerWords,
  AREA_WORDS,
  areaOf,
  arrivedWords,
  AREAS,
  CANCEL_REASON_WORDS,
  byWords,
  cancelReasonWords,
  earlierWords,
  locationWords,
  MESSAGES,
  NO_LOCATION_WORDS,
  planWords,
  noLocationWords,
  notesWords,
  READ_REFUSALS,
  readRefusalWords,
  REASON_WORDS,
  tasksWords,
  updatedWords,
  VISIT_STATE_WORDS,
} from '../lib/words.ts';

const MIGRATIONS = new URL('../../backend/supabase/migrations/', import.meta.url);

// Oldest first: every file name starts with its time.
const ALL_SQL = readdirSync(MIGRATIONS)
  .filter((name) => name.endsWith('.sql'))
  .sort()
  .map((name) => readFileSync(new URL(name, MIGRATIONS), 'utf8'));

// Every text the SQL raises, once each, sorted.
function raisedTexts(sql: string): string[] {
  const texts = [...sql.matchAll(/raise exception '((?:[^']|'')*)'/g)].map((found) =>
    found[1].replaceAll("''", "'"),
  );
  return [...new Set(texts)].sort();
}

// The body of a function as it is NOW. A merged migration is never edited: a
// function is changed by writing it again in a later one, so the last wins.
function currentBody(name: string): string {
  const opening = new RegExp(`create (?:or replace )?function ${name.replace('.', '\\.')}\\(`, 'gi');
  const last = ALL_SQL.flatMap((sql) =>
    [...sql.matchAll(opening)].map((found) => sql.slice(found.index)),
  ).at(-1);
  assert.ok(last, `${name} is not in any migration`);
  const end = last.indexOf('end $$;');
  assert.notEqual(end, -1, `the end of ${name} was not found`);
  return last.slice(0, end);
}

describe('the same words as the phone', () => {
  it('visit states', () => {
    assert.deepEqual(VISIT_STATE_WORDS, PHONE_STATE_WORDS);
  });

  it('care areas, in the same order', () => {
    assert.deepEqual([...AREAS], [...phoneTasks.AREAS]);
    assert.deepEqual(AREA_WORDS, phoneTasks.AREA_WORDS);
  });

  it('reasons for "Not done"', () => {
    assert.deepEqual(REASON_WORDS, phoneTasks.REASON_WORDS);
  });

  it('a whole answer, known and unknown codes', () => {
    const answers: [string | null, string | null][] = [
      ['done', null],
      ['not_done', 'client_declined'],
      ['not_done', 'a_new_reason'],
      ['not_done', 'constructor'],
      ['not_done', null],
    ];
    for (const [outcome, reason] of answers) {
      assert.equal(answerWords(outcome, reason), phoneTasks.answerWords(outcome, reason));
    }
  });

  it('an area this app does not know goes under Other', () => {
    for (const code of ['mobilising', 'a_new_area', 'constructor', '', null]) {
      assert.equal(areaOf(code), phoneTasks.areaOf(code));
    }
  });
});

describe('the day list', () => {
  it('counts tasks, and names only what there is', () => {
    assert.equal(tasksWords(3, 1, 2), '3 done, 1 not done, 2 not answered');
    assert.equal(tasksWords(0, 0, 4), '4 not answered');
    assert.equal(tasksWords(2, 0, 0), '2 done');
    assert.equal(tasksWords(0, 1, 0), '1 not done');
    assert.equal(tasksWords(0, 0, 0), 'No tasks');
  });

  it('counts notes', () => {
    assert.equal(notesWords(0), 'No notes');
    assert.equal(notesWords(1), '1 note');
    assert.equal(notesWords(2), '2 notes');
  });

  it('says whose time it is', () => {
    assert.equal(
      updatedWords('09:05', 'Europe/London'),
      "Updated at 09:05. All times are in the agency's time zone (Europe/London).",
    );
  });
});

describe('no location', () => {
  it('has words for every reason the phone can send', () => {
    assert.deepEqual(Object.keys(NO_LOCATION_WORDS).sort(), [...LOCATION_REASONS].sort());
  });

  it('says only "No location" when no reason was sent (an older app)', () => {
    assert.equal(noLocationWords(null), 'No location');
  });

  it('shows a reason it does not know as "another reason"', () => {
    assert.equal(noLocationWords('timed_out'), 'No location: the phone did not find it in time');
    assert.equal(noLocationWords('a_new_reason'), 'No location: another reason');
    assert.equal(noLocationWords('constructor'), 'No location: another reason');
  });
});

describe('who, when and where', () => {
  it('gives the accuracy in whole metres, never the place', () => {
    assert.equal(locationWords(12.4), 'Location recorded, accuracy about 12 m');
    assert.equal(locationWords(0), 'Location recorded, accuracy about 1 m');
    assert.equal(locationWords(null), 'Location recorded');
  });

  it('says who and when, also without a name', () => {
    assert.equal(byWords('Test Carer', '09:05'), 'Test Carer, 09:05');
    assert.equal(byWords(null, '09:05'), 'Name not recorded, 09:05');
    assert.equal(arrivedWords('11:30'), 'Arrived at 11:30');
  });

  it('counts what is folded away', () => {
    assert.equal(earlierWords(1, 'answer'), '1 earlier answer');
    assert.equal(earlierWords(2, 'answer'), '2 earlier answers');
    assert.equal(earlierWords(3, 'version'), '3 earlier versions');
  });
});

it('the whole plan in words, also without a name', () => {
  const times = 'Thu 31 Dec 2026, 09:00 to 10:00, UK time';
  assert.equal(planWords('Test Client', 'Test Carer', times), `Test Client with Test Carer. ${times}`);
  assert.equal(planWords('Test Client', null, times), `Test Client with Name not recorded. ${times}`);
});

describe('cancel reasons', () => {
  it('has the words the owner decided (30 Dec 2026)', () => {
    assert.deepEqual(CANCEL_REASON_WORDS, {
      client_cancelled: 'Client cancelled',
      client_unavailable: 'Client not available',
      staff_unavailable: 'Staff not available',
      created_in_error: 'Created by mistake',
      other: 'Another reason',
    });
  });

  it('knows exactly the codes the database allows', () => {
    // The last migration that holds the list.
    const list = ALL_SQL.flatMap((sql) => [
      ...sql.matchAll(/\bcancel_reason in \(([^)]*)\)/g),
    ]).at(-1);
    assert.ok(list, 'the list of cancel reasons was not found');
    const codes = [...list[1].matchAll(/'([a-z_]+)'/g)].map((found) => found[1]);
    assert.deepEqual(Object.keys(CANCEL_REASON_WORDS).sort(), codes.sort());
  });

  it('shows a code it does not know as "Another reason"', () => {
    assert.equal(cancelReasonWords('a_new_code'), 'Another reason');
    assert.equal(cancelReasonWords('constructor'), 'Another reason');
  });
});

describe('refusals', () => {
  it('knows every refusal of add_visit, letter for letter, and no others', () => {
    const raised = raisedTexts(currentBody('public.add_visit'));
    assert.ok(raised.length >= 10, 'too few refusals found: the search is broken');
    assert.deepEqual(Object.keys(ADD_VISIT_REFUSALS).sort(), raised);
  });

  it('knows every refusal of the three reads, letter for letter, and no others', () => {
    // The three functions the web calls, and the two helpers inside them.
    const raised = raisedTexts(
      [
        'public.list_visits',
        'public.read_visit',
        'public.list_clients_to_schedule',
        'private.manager_reader',
        'private.log_view',
      ]
        .map(currentBody)
        .join('\n'),
    );
    assert.ok(raised.length >= 8, 'too few refusals found: the search is broken');
    assert.deepEqual(Object.keys(READ_REFUSALS).sort(), raised);
  });

  it('says "Nothing was added." after every known refusal of add_visit', () => {
    for (const text of Object.keys(ADD_VISIT_REFUSALS)) {
      assert.match(addVisitRefusalWords(text) ?? '', /\. Nothing was added\.$/);
    }
  });

  it('never passes on a text it does not know', () => {
    const unknown = [
      'Failing row contains (Test Client B3, 1940-02-28)',
      'This request must run under READ COMMITTED, not serializable',
      'You cannot see this visit ', // One space too many is not the known text.
      'constructor',
      '',
    ];
    for (const text of unknown) {
      assert.equal(readRefusalWords(text), null);
      assert.equal(addVisitRefusalWords(text), null);
    }
  });
});

describe('situations that must never look the same', () => {
  it('no visits, refused, sign-in ended, no connection and an error all differ', () => {
    const texts = [
      MESSAGES.noVisits,
      readRefusalWords('You cannot see this visit'),
      MESSAGES.signInEnded,
      MESSAGES.noConnection,
      MESSAGES.readFailed,
    ];
    assert.equal(new Set(texts).size, texts.length);
    for (const text of texts) assert.ok(text);
  });

  it('every problem that can pass says what to do next (owner, 31 Dec 2026)', () => {
    const { noConnection, signInNoConnection, notCheckedNoConnection } = MESSAGES;
    for (const text of [noConnection, signInNoConnection, notCheckedNoConnection]) {
      assert.match(text, /Check your internet connection/);
    }
    // The server answered, or was too slow: not the reader's connection.
    for (const text of [MESSAGES.timedOut, MESSAGES.readFailed, MESSAGES.notChecked]) {
      assert.match(text, /try again/);
      assert.doesNotMatch(text, /connection/);
    }
    assert.match(MESSAGES.dashboardOff, /contact your manager/);
    // Trying again could add the visit twice.
    assert.match(MESSAGES.addUnknown, /Refresh the list before you try again/);
  });

  it('only the empty day says that there are no visits', () => {
    const others = [
      ...Object.values(READ_REFUSALS),
      ...Object.values(ADD_VISIT_REFUSALS),
      ...Object.entries(MESSAGES)
        .filter(([name]) => name !== 'noVisits')
        .map(([, text]) => text),
    ];
    for (const text of others) assert.doesNotMatch(text, /no visits/i);
  });

  it('an unknown result of the form never says that nothing was added', () => {
    assert.equal(
      MESSAGES.addUnknown,
      'We do not know if the visit was added. Refresh the list before you try again.',
    );
  });

  it('a wrong email and a wrong password have one text', () => {
    assert.equal(MESSAGES.wrongEmailOrPassword, 'The email or password is not right.');
  });
});
