// The words after a sign-in has ended (Task 19b, lib/start-words.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import type { Left } from '../lib/sign-in.ts';
import { startWords } from '../lib/start-words.ts';
import { startAddress } from '../lib/supabase.ts';
import { MESSAGES } from '../lib/words.ts';

const words = (why: Left, adding = false) => startWords(startAddress(why, adding).slice(1));

describe('the words on the sign-in page', () => {
  it('says why, for every reason that travels', () => {
    assert.equal(words('signed_out'), MESSAGES.signedOut);
    assert.equal(words('idle'), MESSAGES.idleEnded);
    assert.equal(words('ended'), MESSAGES.signInEnded);
    assert.equal(words('access_changed'), MESSAGES.accessChanged);
    assert.equal(words('not_active'), MESSAGES.notActive);
    assert.equal(words('not_for_carers'), MESSAGES.notForCarers);
    assert.equal(words('dashboard_off'), MESSAGES.dashboardOff);
    assert.equal(words('new_sign_in'), null);
  });

  it('tells to check the list when a visit was on its way, and says it once', () => {
    const count = (text: string | null) => text?.split(MESSAGES.checkTheList).length;
    for (const why of ['signed_out', 'idle', 'ended', 'access_changed', 'not_active'] as const) {
      assert.equal(count(words(why, true)), 2, why);
    }
    assert.equal(count(words('signed_out')), 1);
  });

  it('says nothing for an address that somebody made up', () => {
    const made = ['', '?', '?adding=1', '?left=', '?left=IDLE', '?left=<b>x</b>', '?left=new_sign_in'];
    // Names that every object has by itself.
    made.push('?left=constructor', '?left=toString', '?left=__proto__', '?left=hasOwnProperty');
    for (const search of made) assert.equal(startWords(search), null, search);
    assert.equal(startWords('?left=signed_out&adding=<b>'), MESSAGES.signedOut);
  });
});
