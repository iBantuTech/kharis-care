// Tests for src/lib/visits/task-rules.ts: care areas and reasons in plain
// words, grouping and ordering, the current answer, and the two lines under a
// task. Run with: npm test
// The codes and words are the server's: see backend/docs/care-tasks.md.
// Fake labels only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  type AnswerForOrder,
  answerWords,
  AREA_WORDS,
  areaOf,
  AREAS,
  currentAnswer,
  groupTasks,
  isSameAnswer,
  NOT_THERE_LINE,
  NOTE_OFFER_LINE,
  offersNote,
  REASON_WORDS,
  REASONS,
  showsNotThereLine,
  type TaskForGroup,
} from '../src/lib/visits/task-rules.ts';

describe('care areas', () => {
  test('the ten areas of the paper plan, in its order, with their words', () => {
    assert.deepEqual(
      AREAS.map((area) => AREA_WORDS[area]),
      [
        'Safe environment',
        'Communication',
        'Breathing',
        'Eating and drinking',
        'Elimination',
        'Personal cleansing and dressing',
        'Body temperature',
        'Mobilising',
        'Sleeping',
        'Other',
      ],
    );
  });

  test('an unknown, empty or missing area is "other"', () => {
    assert.equal(areaOf('breathing'), 'breathing');
    for (const code of ['nutrition', '', null, undefined]) {
      assert.equal(areaOf(code), 'other', String(code));
    }
  });
});

describe('reasons and answer words', () => {
  test('the six reasons, in order, with the server words', () => {
    assert.deepEqual(
      REASONS.map((reason) => [reason, REASON_WORDS[reason]]),
      [
        ['client_declined', 'Client said no'],
        ['client_unwell', 'Client was unwell'],
        ['client_unavailable', 'Client was not there'],
        ['not_needed_today', 'Not needed today'],
        ['could_not_complete', 'Could not finish it'],
        ['other', 'Another reason'],
      ],
    );
  });

  test('done, not done with a reason, and an unknown reason', () => {
    assert.equal(answerWords('done', null), 'Done');
    assert.equal(answerWords('not_done', 'client_declined'), 'Not done: Client said no');
    assert.equal(answerWords('not_done', 'something_new'), 'Not done: Another reason');
    assert.equal(answerWords('not_done', null), 'Not done: Another reason');
  });
});

describe('grouping the tasks', () => {
  const task = (
    id: string,
    area: string | null,
    sortOrder: number | string | null,
    label = id,
  ): TaskForGroup => ({ id, area, label, sortOrder });
  const shape = (tasks: TaskForGroup[]) =>
    groupTasks(tasks).map((group) => [group.words, group.tasks.map((one) => one.id)]);

  test('groups in the paper plan order, empty ones left out', () => {
    assert.deepEqual(
      shape([task('s', 'sleeping', 0), task('b', 'breathing', 0), task('e', 'safe_environment', 0)]),
      [
        ['Safe environment', ['e']],
        ['Breathing', ['b']],
        ['Sleeping', ['s']],
      ],
    );
  });

  test('inside a group: by sort order, then label, then id', () => {
    assert.deepEqual(
      shape([
        task('t3', 'mobilising', 2, 'Walk'),
        task('t2', 'mobilising', 1, 'Stand'),
        task('t1', 'mobilising', 1, 'Help up'),
        task('t5', 'mobilising', 3, 'Same'),
        task('t4', 'mobilising', 3, 'Same'),
      ]),
      [['Mobilising', ['t1', 't2', 't3', 't4', 't5']]],
    );
  });

  test('a sort order as text is read as a number', () => {
    assert.deepEqual(shape([task('ten', 'other', '10'), task('nine', 'other', '9'), task('two', 'other', 2)]), [
      ['Other', ['two', 'nine', 'ten']],
    ]);
  });

  test('a missing sort order goes last', () => {
    assert.deepEqual(shape([task('none', 'other', null), task('one', 'other', 1)]), [
      ['Other', ['one', 'none']],
    ]);
  });

  test('an unknown area lands in "Other"', () => {
    assert.deepEqual(shape([task('x', 'nutrition', 0), task('y', null, 1)]), [['Other', ['x', 'y']]]);
  });

  test('no tasks: no groups', () => {
    assert.deepEqual(groupTasks([]), []);
  });
});

describe('the current answer', () => {
  const answer = (
    id: string,
    occurredAt: number,
    outcome: string,
    corrects: string | null = null,
    receivedAt: number | null = 100,
  ): AnswerForOrder => ({
    id,
    corrects,
    occurredAt,
    receivedAt,
    outcome,
    reason: outcome === 'done' ? null : 'other',
  });

  test('no answers: none', () => {
    assert.equal(currentAnswer([]), null);
  });

  test('the newest wins', () => {
    assert.equal(currentAnswer([answer('a', 1, 'done'), answer('b', 2, 'not_done')])?.id, 'b');
  });

  test('a corrected answer is left out, even with a later phone time', () => {
    assert.equal(currentAnswer([answer('a', 5, 'done'), answer('b', 2, 'not_done', 'a')])?.id, 'b');
  });

  test('a correction of a correction', () => {
    assert.equal(
      currentAnswer([answer('a', 1, 'done'), answer('b', 2, 'not_done', 'a'), answer('c', 3, 'done', 'b')])
        ?.id,
      'c',
    );
  });

  test('an answer still waiting to upload counts', () => {
    assert.equal(
      currentAnswer([answer('a', 1, 'done'), answer('b', 2, 'not_done', 'a', null)])?.id,
      'b',
    );
  });
});

describe('the same answer again', () => {
  const done = { outcome: 'done', reason: null };
  const said_no = { outcome: 'not_done', reason: 'client_declined' };

  test('done and done', () => {
    assert.equal(isSameAnswer(done, 'done', null), true);
  });

  test('not done: the same reason is the same, another is not', () => {
    assert.equal(isSameAnswer(said_no, 'not_done', 'client_declined'), true);
    assert.equal(isSameAnswer(said_no, 'not_done', 'client_unwell'), false);
  });

  test('done and not done differ', () => {
    assert.equal(isSameAnswer(done, 'not_done', 'other'), false);
    assert.equal(isSameAnswer(said_no, 'done', null), false);
  });

  test('no current answer: never the same', () => {
    assert.equal(isSameAnswer(null, 'done', null), false);
  });
});

describe('the lines under a task', () => {
  test('the words', () => {
    assert.equal(NOT_THERE_LINE, 'If the client did not answer the door, call the office now.');
    assert.equal(NOTE_OFFER_LINE, 'Add a note about this?');
  });

  test('"not there" only for Client was not there', () => {
    assert.equal(showsNotThereLine({ outcome: 'not_done', reason: 'client_unavailable' }), true);
    for (const reason of REASONS.filter((one) => one !== 'client_unavailable')) {
      assert.equal(showsNotThereLine({ outcome: 'not_done', reason }), false, reason);
    }
    assert.equal(showsNotThereLine({ outcome: 'done', reason: null }), false);
    assert.equal(showsNotThereLine(null), false);
  });

  test('the note offer only for Another reason', () => {
    assert.equal(offersNote({ outcome: 'not_done', reason: 'other' }), true);
    for (const reason of REASONS.filter((one) => one !== 'other')) {
      assert.equal(offersNote({ outcome: 'not_done', reason }), false, reason);
    }
    assert.equal(offersNote({ outcome: 'done', reason: null }), false);
    assert.equal(offersNote(null), false);
  });
});
