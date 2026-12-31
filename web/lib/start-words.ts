// The words on the sign-in page after a sign-in has ended (Task 19b).
//
// The reason comes as a code in the address (startAddress in supabase.ts).
// Anybody can write an address, so only the codes we know give words, and the
// words are always ours.
//
// Pure. Tested in web/tests/start-words.test.ts.

import type { Left } from './sign-in.ts';
import { MESSAGES } from './words.ts';

// new_sign_in never travels: there is nothing to explain.
const WORDS: Record<Exclude<Left, 'new_sign_in'>, string> = {
  signed_out: MESSAGES.signedOut,
  idle: MESSAGES.idleEnded,
  ended: MESSAGES.signInEnded,
  access_changed: MESSAGES.accessChanged,
  not_active: MESSAGES.notActive,
  not_for_carers: MESSAGES.notForCarers,
  dashboard_off: MESSAGES.dashboardOff,
};

const isKnown = (code: string): code is keyof typeof WORDS => Object.hasOwn(WORDS, code);

// search: "?left=idle&adding=1". null: nothing to say.
export function startWords(search: string): string | null {
  const asked = new URLSearchParams(search);
  const code = asked.get('left') ?? '';
  if (!isKnown(code)) return null;
  const words = WORDS[code];
  if (asked.get('adding') !== '1' || words.includes(MESSAGES.checkTheList)) return words;
  return `${words} ${MESSAGES.checkTheList}`;
}
