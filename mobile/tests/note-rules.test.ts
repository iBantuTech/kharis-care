// Tests for src/lib/visits/note-rules.ts: the note limits, counted exactly as
// the server counts them, and the current-notes rule. Run with: npm test
// The rules are in backend/docs/visit-notes.md ("The byte rule", "The current
// notes"). Fake words only.

import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { NOTE_MAX_BYTES, NOTE_MAX_CHARS } from '../src/lib/visits/constants.ts';
import {
  currentNotes,
  fitNote,
  noteBody,
  noteBytes,
  noteChars,
  type NoteForOrder,
  roomLeft,
} from '../src/lib/visits/note-rules.ts';

const EMOJI = '\u{1F600}'; // Two JavaScript units, one character, four bytes.

// What the server counts: the UTF-8 length of the JSON text minus its quotes.
const asSent = (text: string) => Buffer.byteLength(JSON.stringify(text), 'utf8') - 2;

describe('the limits are the server limits', () => {
  test('1,500 characters and 3,000 bytes', () => {
    assert.equal(NOTE_MAX_CHARS, 1500);
    assert.equal(NOTE_MAX_BYTES, 3000);
  });
});

describe('characters', () => {
  test('plain words, accents, euro sign', () => {
    assert.equal(noteChars(''), 0);
    assert.equal(noteChars('Made tea'), 8);
    assert.equal(noteChars('é€'), 2);
  });

  test('an emoji is one character', () => {
    assert.equal(EMOJI.length, 2);
    assert.equal(noteChars(EMOJI), 1);
    assert.equal(noteChars(`ok ${EMOJI}${EMOJI}`), 5);
  });
});

describe('bytes as sent', () => {
  test('one character each', () => {
    const cases: [string, number][] = [
      ['a', 1],
      ['é', 2],
      ['€', 3],
      [EMOJI, 4],
      ['\n', 2],
      ['\r', 2],
      ['\t', 2],
      ['\b', 2],
      ['\f', 2],
      ['"', 2],
      ['\\', 2],
      ['\u0001', 6],
      ['\u001f', 6],
      ['\u007f', 1],
      ['/', 1],
    ];
    for (const [text, bytes] of cases) {
      assert.equal(noteBytes(text), bytes, JSON.stringify(text));
      assert.equal(noteBytes(text), asSent(text), `matches JSON for ${JSON.stringify(text)}`);
    }
  });

  test('a mixed note matches JSON.stringify in UTF-8 minus 2', () => {
    const text = `She said "no" \\ then\n\tyes ${EMOJI} €5 \u0002 café`;
    assert.equal(noteBytes(text), asSent(text));
  });

  test('half an emoji on its own matches JSON too', () => {
    const half = EMOJI[0];
    assert.equal(noteBytes(half), 6);
    assert.equal(noteBytes(half), asSent(half));
  });
});

describe('the counter', () => {
  test('empty: the whole 1,500', () => {
    assert.equal(roomLeft(''), 1500);
  });

  test('plain words: the characters run out first', () => {
    assert.equal(roomLeft('a'.repeat(100)), 1400);
  });

  test('emoji: the bytes run out first', () => {
    // 600 emoji: 900 characters left, but only 600 bytes left.
    assert.equal(roomLeft(EMOJI.repeat(600)), 600);
  });

  test('never below 0', () => {
    assert.equal(roomLeft('a'.repeat(1600)), 0);
    assert.equal(roomLeft(EMOJI.repeat(800)), 0);
  });
});

describe('cutting at the limit', () => {
  const fits = (text: string) => noteChars(text) <= NOTE_MAX_CHARS && noteBytes(text) <= NOTE_MAX_BYTES;

  test('exactly 1,500 letters: kept whole', () => {
    const text = 'a'.repeat(1500);
    assert.deepEqual(fitNote(text), { text, cut: false });
  });

  test('1,501 letters: cut to 1,500', () => {
    assert.deepEqual(fitNote('a'.repeat(1501)), { text: 'a'.repeat(1500), cut: true });
  });

  test('1,500 line breaks (3,000 bytes) kept; 1,501 cut', () => {
    const full = '\n'.repeat(1500);
    assert.deepEqual(fitNote(full), { text: full, cut: false });
    assert.deepEqual(fitNote(`${full}\n`), { text: full, cut: true });
  });

  test('751 emoji: cut to 750, no emoji broken', () => {
    const { text, cut } = fitNote(EMOJI.repeat(751));
    assert.equal(cut, true);
    assert.equal(text, EMOJI.repeat(750));
    assert.equal(noteBytes(text), 3000);
  });

  test('a byte limit inside an emoji: the emoji goes whole', () => {
    // 2,998 letters' worth of bytes, then an emoji that needs 4 more.
    const start = '"'.repeat(1499); // 1,499 characters, 2,998 bytes.
    const { text, cut } = fitNote(`${start}${EMOJI}`);
    assert.equal(cut, true);
    assert.equal(text, start);
  });

  test('a long paste of quotes and line breaks always fits after cutting', () => {
    const paste = `"Line"\n\\${EMOJI}\u0003€`.repeat(500);
    const { text, cut } = fitNote(paste);
    assert.equal(cut, true);
    assert.ok(fits(text));
    assert.ok(paste.startsWith(text));
    // Nothing more could have been kept.
    const next = [...paste.slice(text.length)][0];
    assert.ok(!fits(text + next));
  });

  test('a short note is never cut', () => {
    assert.deepEqual(fitNote('Made tea'), { text: 'Made tea', cut: false });
  });
});

describe('what is saved', () => {
  test('trimmed at both ends, the inside kept as typed', () => {
    assert.equal(noteBody('  \n Made tea.\n\nWent well.  \n'), 'Made tea.\n\nWent well.');
  });

  test('blank: cannot be saved', () => {
    for (const text of ['', ' ', '\n\n', ' \t \n ', '\u00a0']) {
      assert.equal(noteBody(text), null, JSON.stringify(text));
    }
  });
});

describe('the current notes', () => {
  const note = (
    id: string,
    occurredAt: number | null,
    corrects: string | null = null,
    receivedAt: number | null = null,
  ): NoteForOrder => ({ id, corrects, occurredAt, receivedAt });
  const ids = (notes: NoteForOrder[]) => currentNotes(notes).map((one) => one.id);

  test('newest first', () => {
    assert.deepEqual(ids([note('a', 1), note('c', 3), note('b', 2)]), ['c', 'b', 'a']);
  });

  test('a corrected note is left out', () => {
    assert.deepEqual(ids([note('a', 1), note('b', 2, 'a'), note('c', 3)]), ['c', 'b']);
  });

  test('a correction of a correction leaves only the last', () => {
    assert.deepEqual(ids([note('a', 1), note('b', 2, 'a'), note('c', 3, 'b')]), ['c']);
  });

  test('a correction with an earlier phone time still replaces its note', () => {
    assert.deepEqual(ids([note('a', 5), note('b', 2, 'a')]), ['b']);
  });

  test('a correction whose note is not on the phone is still shown', () => {
    assert.deepEqual(ids([note('b', 2, 'gone')]), ['b']);
  });

  test('same phone time: by server time, a waiting note counts as newer', () => {
    assert.deepEqual(ids([note('a', 1, null, 10), note('b', 1, null, 20), note('c', 1)]), [
      'c',
      'b',
      'a',
    ]);
  });

  test('same times: by id, highest first', () => {
    assert.deepEqual(ids([note('a', 1, null, 10), note('b', 1, null, 10)]), ['b', 'a']);
  });

  test('no phone time: last', () => {
    assert.deepEqual(ids([note('a', null), note('b', 1)]), ['b', 'a']);
  });

  test('the input list is not changed', () => {
    const notes = [note('a', 1), note('b', 2)];
    currentNotes(notes);
    assert.deepEqual(
      notes.map((one) => one.id),
      ['a', 'b'],
    );
  });
});
