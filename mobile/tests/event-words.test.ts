// Tests for src/lib/visits/event-words.ts. Run with: npm test

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  EVENT_STATUS_WORDS,
  eventStatus,
  rejectedRecordWords,
  rejectedWords,
} from '../src/lib/visits/event-words.ts';

const RECEIVED = '2027-01-20 09:00:03Z';

describe('where an event has got to', () => {
  test('waiting, then uploaded, then saved', () => {
    const event = { receivedAt: null, rejected: false, waiting: true };
    assert.equal(eventStatus(event), 'waiting');
    assert.equal(eventStatus({ ...event, waiting: false }), 'uploaded');
    assert.equal(eventStatus({ ...event, waiting: false, receivedAt: RECEIVED }), 'saved');
  });

  test('a rejected event never looks uploaded or waiting', () => {
    for (const waiting of [true, false]) {
      assert.equal(eventStatus({ receivedAt: null, rejected: true, waiting }), 'rejected');
    }
  });

  test('a rejected event that someone accepted is saved', () => {
    assert.equal(eventStatus({ receivedAt: RECEIVED, rejected: true, waiting: false }), 'saved');
  });

  test('the same four words as for notes', () => {
    assert.deepEqual(Object.values(EVENT_STATUS_WORDS), [
      'Waiting to upload',
      'Uploaded, waiting for confirmation',
      'Saved',
      'Rejected',
    ]);
  });
});

describe('why an event was rejected', () => {
  test('each of the six reasons has its own words', () => {
    const reasons = [
      'author_not_active',
      'access_changed',
      'agency_contained',
      'visit_not_assigned',
      'already_recorded',
      'invalid_record',
    ];
    assert.equal(new Set(reasons.map((reason) => rejectedWords('check_in', reason))).size, 6);
  });

  test('the words name the right action', () => {
    assert.equal(
      rejectedWords('check_in', 'already_recorded'),
      'This visit already has a check-in. Your manager will decide.',
    );
    assert.equal(
      rejectedWords('check_out', 'already_recorded'),
      'This visit already has a check-out. Your manager will decide.',
    );
    assert.match(rejectedWords('check_out', 'not_sent'), /^This check-out could not be sent\./);
  });

  test('an unknown reason gets the general words', () => {
    const general = rejectedWords('check_in', 'invalid_record');
    assert.equal(rejectedWords('check_in', 'added_later'), general);
    assert.equal(rejectedWords('check_in', null), general);
  });
});

describe('why an answer or a note was rejected (Task 18c)', () => {
  const GENERAL = 'Something in this record was not right. Your manager will decide.';

  test('the same words as for events', () => {
    for (const what of ['answer', 'note'] as const) {
      for (const reason of ['author_not_active', 'access_changed', 'agency_contained']) {
        assert.equal(rejectedRecordWords(what, reason), rejectedWords('check_in', reason), reason);
      }
    }
  });

  test('not on your list: a note says its words are kept here', () => {
    assert.equal(
      rejectedRecordWords('answer', 'visit_not_assigned'),
      'This visit is not on your list. Your manager will decide.',
    );
    assert.equal(
      rejectedRecordWords('note', 'visit_not_assigned'),
      'This visit is not on your list. Your manager will decide. ' +
        'Your words are kept on this phone; please tell your manager what you wrote.',
    );
  });

  test('not sent: still on this phone', () => {
    assert.equal(
      rejectedRecordWords('answer', 'not_sent'),
      'This answer could not be sent. It is still on this phone. Please tell your manager.',
    );
    assert.equal(
      rejectedRecordWords('note', 'not_sent'),
      'This note could not be sent. It is still on this phone. Please tell your manager.',
    );
  });

  test('the general words for anything else', () => {
    for (const reason of ['invalid_record', 'something_new', null, 'already_recorded']) {
      assert.equal(rejectedRecordWords('answer', reason), GENERAL, String(reason));
      assert.equal(rejectedRecordWords('note', reason), GENERAL, String(reason));
    }
  });
});
