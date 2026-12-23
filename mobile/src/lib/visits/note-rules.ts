// The rules for visit notes (Task 18c): how long a note may be, what is saved,
// and which notes are current.
//
// The limits are the server's (backend/docs/visit-notes.md, "The byte rule"),
// counted exactly as the server counts them, so a note the phone lets through
// is never refused as too large.
//
// Pure: no database, no network, no screen. Tested in
// mobile/tests/note-rules.test.ts. Never log a note's words.

import { NOTE_MAX_BYTES, NOTE_MAX_CHARS } from './constants.ts';

// --- Counting -----------------------------------------------------------------

// How many bytes one character takes once the note is written as JSON and
// sent as UTF-8. JavaScript's JSON.stringify and Postgres's to_jsonb write
// the same escapes:
// - a quote mark or backslash: \" and \\, 2 bytes;
// - backspace, tab, line break, form feed, carriage return: \b \t \n \f \r, 2;
// - any other control character: \u0001 and so on, 6;
// - half of an emoji pair standing alone (cannot really be stored): \ud83d, 6;
// - everything else as UTF-8: 1 to 4.
function sentBytes(character: string): number {
  const code = character.codePointAt(0) ?? 0;
  if (code === 0x22 || code === 0x5c) return 2;
  if (code < 0x20) {
    return code === 0x08 || code === 0x09 || code === 0x0a || code === 0x0c || code === 0x0d
      ? 2
      : 6;
  }
  if (code < 0x80) return 1;
  if (code < 0x800) return 2;
  if (code >= 0xd800 && code <= 0xdfff) return 6;
  if (code < 0x10000) return 3;
  return 4;
}

// Whole characters, as Postgres counts them: an emoji is one.
// (Spreading a string walks whole characters, never half an emoji.)
export function noteChars(text: string): number {
  return [...text].length;
}

// Bytes as the server counts them: octet_length(to_jsonb(body)::text) - 2,
// the same as the UTF-8 length of JSON.stringify(body) minus its two quote
// marks.
export function noteBytes(text: string): number {
  let bytes = 0;
  for (const character of text) bytes += sentBytes(character);
  return bytes;
}

// The counter under the note box: the smaller of the characters left and the
// bytes left, never below 0. For plain words the characters run out first;
// for many line breaks, quote marks or emoji the bytes do. Either way at least
// this many plain letters still fit.
export function roomLeft(text: string): number {
  return Math.max(0, Math.min(NOTE_MAX_CHARS - noteChars(text), NOTE_MAX_BYTES - noteBytes(text)));
}

// What the note box keeps when typing or pasting goes past a limit: the
// longest start of the text that fits both limits. Cut between whole
// characters, so no emoji is broken in half. (An emoji made of several joined
// pieces may lose its last pieces when it lands exactly at the limit; the
// rest is still a valid note.)
export function fitNote(text: string): { text: string; cut: boolean } {
  let chars = 0;
  let bytes = 0;
  let end = 0; // In JavaScript string units.
  for (const character of text) {
    chars += 1;
    bytes += sentBytes(character);
    if (chars > NOTE_MAX_CHARS || bytes > NOTE_MAX_BYTES) {
      return { text: text.slice(0, end), cut: true };
    }
    end += character.length;
  }
  return { text, cut: false };
}

// The words as they will be saved: trimmed at both ends (the owner's
// decision, 2026-12-22). null: nothing is left, so the note cannot be saved.
// The phone counts more characters as spaces than the server does, so
// anything kept here is never blank for the server.
export function noteBody(text: string): string | null {
  const body = text.trim();
  return body === '' ? null : body;
}

// --- The current notes --------------------------------------------------------

// What currentNotes() needs of a note. Times in milliseconds; receivedAt is
// null while the server's copy has not arrived (waiting or rejected).
export type NoteForOrder = {
  id: string;
  corrects: string | null;
  occurredAt: number | null;
  receivedAt: number | null;
};

// Newest first: by the phone's time, then the server's time, then the id.
// No phone time: last. No server time yet: newer than one the server has.
function newestFirst(a: NoteForOrder, b: NoteForOrder): number {
  const byOccurred = (b.occurredAt ?? -Infinity) - (a.occurredAt ?? -Infinity);
  if (byOccurred !== 0 && !Number.isNaN(byOccurred)) return byOccurred;
  const byReceived = (b.receivedAt ?? Infinity) - (a.receivedAt ?? Infinity);
  if (byReceived !== 0 && !Number.isNaN(byReceived)) return byReceived;
  return a.id < b.id ? 1 : a.id > b.id ? -1 : 0;
}

// The server's rule (backend/docs/visit-notes.md, "The current notes"): leave
// out every note that another note corrects, then show the rest newest first.
// Pass every note this phone knows, waiting and rejected ones included. A
// correction replaces its note even when the phone's clock made it look
// older.
export function currentNotes<T extends NoteForOrder>(notes: readonly T[]): T[] {
  const corrected = new Set<string>();
  for (const note of notes) {
    if (note.corrects) corrected.add(note.corrects);
  }
  return notes.filter((note) => !corrected.has(note.id)).sort(newestFirst);
}
