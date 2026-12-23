// Tests for src/lib/powersync/upload-result.ts: what the phone does with each
// answer of the server's two upload doors. Run with: npm test
// The messages must match the server's word for word: see
// backend/docs/held-records.md, "Errors".

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { classifyUpload } from '../src/lib/powersync/upload-result.ts';

const answer = (data: unknown) => classifyUpload({ data, error: null, status: 200 });
const refusal = (message: string, code: string | undefined = 'P0001', status = 400) =>
  classifyUpload({ data: null, error: { code, message }, status });

describe('answers', () => {
  test('filed: done', () => {
    for (const outcome of ['stored', 'duplicate'] as const) {
      assert.deepEqual(answer({ outcome, reason_code: null }), { kind: 'done', outcome });
    }
  });

  test('held, with each of the six reasons', () => {
    for (const reason of [
      'author_not_active',
      'access_changed',
      'agency_contained',
      'invalid_record',
      'visit_not_assigned',
      'already_recorded',
    ]) {
      for (const outcome of ['held', 'already_held']) {
        assert.deepEqual(answer({ outcome, reason_code: reason }), {
          kind: 'held',
          reason,
          known: true,
        });
      }
    }
  });

  test('held with a reason this app does not know yet: still held', () => {
    const expected = { kind: 'held', reason: 'invalid_record', known: false };
    assert.deepEqual(answer({ outcome: 'held', reason_code: 'added_later' }), expected);
    assert.deepEqual(answer({ outcome: 'held' }), expected);
  });

  test('not an answer from our server: try again, never count it as done', () => {
    for (const data of [null, undefined, '', '<html>Wi-Fi sign-in</html>', {}, { outcome: 'ok' }]) {
      assert.deepEqual(answer(data), { kind: 'retry' });
    }
  });
});

describe('refusals', () => {
  test('sending again later can work: try again', () => {
    for (const message of [
      'Too many records are waiting for a decision; this one will be sent again later',
      'You must be signed in to send a record',
    ]) {
      assert.deepEqual(refusal(message), { kind: 'retry' });
    }
  });

  test('sending again can never work: not sent, kept on the phone', () => {
    for (const message of [
      'You are not a member of an agency',
      'You can only send records as yourself, in your own agency',
      'A record id is required',
      'This record is too large to send',
      'This record id is already in use',
    ]) {
      assert.deepEqual(refusal(message), { kind: 'not_sent', known: true });
    }
  });

  test('a message we do not know: not sent, and marked as not recognised', () => {
    assert.deepEqual(refusal('Something new'), { kind: 'not_sent', known: false });
    assert.deepEqual(refusal('Something new', '23505'), { kind: 'not_sent', known: false });
  });

  test('a value the database could not read: not sent', () => {
    assert.deepEqual(refusal('bad uuid', '22P02'), { kind: 'not_sent', known: true });
  });
});

describe('nothing is wrong with the record: try again', () => {
  test('no network, an expired sign-in, or a busy server', () => {
    for (const status of [0, 401, 404, 408, 429, 500, 503]) {
      assert.deepEqual(refusal('anything', 'P0001', status), { kind: 'retry' }, `HTTP ${status}`);
    }
  });

  test('a deadlock, or a server that is not set up', () => {
    for (const code of ['40P01', '42501', '42883', 'PGRST106', 'PGRST202', 'PGRST203']) {
      assert.deepEqual(refusal('anything', code), { kind: 'retry' }, code);
    }
  });

  test('an error without a code', () => {
    assert.deepEqual(
      classifyUpload({ data: null, error: { message: 'x' }, status: 400 }),
      { kind: 'retry' },
    );
  });
});

describe('the answer and note doors (Task 18c)', () => {
  // submit_task_result and submit_visit_note: backend/docs/care-tasks.md and
  // backend/docs/visit-notes.md. The same answers as the other doors.
  test('filed and held, with each of their five reasons', () => {
    for (const outcome of ['stored', 'duplicate'] as const) {
      assert.deepEqual(answer({ outcome, reason_code: null }), { kind: 'done', outcome });
    }
    for (const reason of [
      'author_not_active',
      'access_changed',
      'agency_contained',
      'visit_not_assigned',
      'invalid_record',
    ]) {
      for (const outcome of ['held', 'already_held']) {
        assert.deepEqual(answer({ outcome, reason_code: reason }), { kind: 'held', reason, known: true });
      }
    }
  });

  test('retry later', () => {
    for (const message of [
      'Too many records are waiting for a decision; this one will be sent again later',
      'You must be signed in to send a record',
    ]) {
      assert.deepEqual(refusal(message), { kind: 'retry' }, message);
    }
  });

  test('never retry: not sent, kept on the phone', () => {
    for (const message of [
      'You are not a member of an agency',
      'You can only send records as yourself, in your own agency',
      'A record id is required',
      'This record is too large to send',
      'This record id is already in use',
    ]) {
      assert.deepEqual(refusal(message), { kind: 'not_sent', known: true }, message);
    }
  });

  test('the door is not on the server yet: try again, never lost', () => {
    assert.deepEqual(refusal('Could not find the function', 'PGRST202', 404), { kind: 'retry' });
    assert.deepEqual(refusal('Could not find the function', 'PGRST202', 400), { kind: 'retry' });
  });
});
