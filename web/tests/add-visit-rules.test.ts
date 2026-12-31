// The rules of the add-visit form (Task 19b, lib/add-visit-rules.ts).
// The laptop is put in Harare: its zone must play no part.

import assert from 'node:assert/strict';
import { after, before, describe, it } from 'node:test';

import {
  changed,
  checkForm,
  checkTimes,
  questionsAbout,
  readClients,
  readTeam,
  type Typed,
  zoneWords,
} from '../lib/add-visit-rules.ts';
import { firstOrSecondWords, MESSAGES } from '../lib/words.ts';

const UK = 'Europe/London';
const LONG_AGO = 0;
const CLIENT = '00000000-0000-4000-8000-000000000001';
const CARER = '00000000-0000-4000-8000-000000000002';
const MANAGER = '00000000-0000-4000-8000-000000000003';

const own = process.env.TZ;
before(() => {
  process.env.TZ = 'Africa/Harare';
});
after(() => {
  if (own === undefined) delete process.env.TZ;
  else process.env.TZ = own;
});

function times(day: string, start: string, end: string, more: Partial<Typed> = {}, now = LONG_AGO) {
  return checkTimes({ day, start, end, whichStart: null, whichEnd: null, ...more }, UK, now);
}

// Two moments as text, or what else came out.
function moments(result: ReturnType<typeof times>): unknown {
  if (result.kind !== 'ready') return result;
  return [new Date(result.start).toISOString(), new Date(result.end).toISOString()];
}

describe('the plan in words on the night the clocks go back', () => {
  const line = (start: string, end: string, more: Partial<Typed> = {}, day = '2027-10-31') => {
    const result = times(day, start, end, more);
    return result.kind === 'ready' ? result.line : result;
  };

  it('says which start was meant', () => {
    assert.equal(
      line('01:30', '03:00', { whichStart: 'first' }),
      'Sun 31 Oct 2027, the first 01:30 to 03:00, UK time',
    );
    assert.equal(
      line('01:30', '03:00', { whichStart: 'second' }),
      'Sun 31 Oct 2027, the second 01:30 to 03:00, UK time',
    );
  });

  it('says which end was meant, also when nobody had to be asked', () => {
    assert.equal(
      line('00:30', '01:15', { whichEnd: 'first' }),
      'Sun 31 Oct 2027, 00:30 to the first 01:15, UK time',
    );
    assert.equal(
      line('01:45', '01:15', { whichStart: 'first' }),
      'Sun 31 Oct 2027, the first 01:45 to the second 01:15, UK time',
    );
  });

  it('says it for a visit that starts the evening before', () => {
    assert.equal(
      line('23:00', '01:30', { whichEnd: 'second' }, '2027-10-30'),
      'Sat 30 Oct 2027 23:00 to Sun 31 Oct 2027 the second 01:30, UK time',
    );
  });
});

describe('an ordinary visit', () => {
  it('in winter and in summer', () => {
    assert.equal(new Date(2027, 0, 15).getTimezoneOffset(), -120, 'the laptop is not in Harare');
    assert.deepEqual(moments(times('2026-12-30', '09:00', '10:00')), [
      '2026-12-30T09:00:00.000Z',
      '2026-12-30T10:00:00.000Z',
    ]);
    assert.deepEqual(moments(times('2027-07-15', '09:00', '10:00')), [
      '2027-07-15T08:00:00.000Z',
      '2027-07-15T09:00:00.000Z',
    ]);
  });

  it('has the whole plan in words', () => {
    const result = times('2026-12-30', '09:00', '10:00');
    assert.equal(result.kind === 'ready' && result.line, 'Wed 30 Dec 2026, 09:00 to 10:00, UK time');
    assert.equal(zoneWords('Europe/Dublin'), 'time in Europe/Dublin');
  });

  it('an end earlier than the start is on the next day, and the line says so', () => {
    const result = times('2026-12-31', '22:00', '06:00');
    assert.deepEqual(moments(result), ['2026-12-31T22:00:00.000Z', '2027-01-01T06:00:00.000Z']);
    assert.equal(
      result.kind === 'ready' && result.line,
      'Thu 31 Dec 2026 22:00 to Fri 1 Jan 2027 06:00, UK time',
    );
  });

  it('may end at midnight', () => {
    assert.deepEqual(moments(times('2026-12-30', '23:00', '00:00')), [
      '2026-12-30T23:00:00.000Z',
      '2026-12-31T00:00:00.000Z',
    ]);
  });
});

describe('the clocks go forward (28 March 2027)', () => {
  it('refuses a start that does not exist', () => {
    assert.deepEqual(times('2027-03-28', '01:30', '03:00'), {
      kind: 'refused',
      words:
        '01:30 does not exist on Sun 28 Mar 2027, because the clocks go forward. Choose another time.',
    });
  });

  it('refuses an end that does not exist, on the same day and on the next', () => {
    const words =
      '01:30 does not exist on Sun 28 Mar 2027, because the clocks go forward. Choose another time.';
    assert.deepEqual(times('2027-03-28', '00:30', '01:30'), { kind: 'refused', words });
    assert.deepEqual(times('2027-03-27', '22:00', '01:30'), { kind: 'refused', words });
  });

  it('a night over the change is one hour shorter', () => {
    assert.deepEqual(moments(times('2027-03-27', '22:00', '06:00')), [
      '2027-03-27T22:00:00.000Z',
      '2027-03-28T05:00:00.000Z',
    ]);
  });
});

describe('the clocks go back (31 October 2027)', () => {
  const DAY = '2027-10-31';

  it('asks which start, and takes the answer', () => {
    assert.deepEqual(times(DAY, '01:30', '03:00'), {
      kind: 'ask',
      about: 'start',
      clock: '01:30',
      words: '01:30 happens twice on Sun 31 Oct 2027, because the clocks go back. Which one?',
    });
    const end = '2027-10-31T03:00:00.000Z';
    assert.deepEqual(moments(times(DAY, '01:30', '03:00', { whichStart: 'first' })), [
      '2027-10-31T00:30:00.000Z',
      end,
    ]);
    assert.deepEqual(moments(times(DAY, '01:30', '03:00', { whichStart: 'second' })), [
      '2027-10-31T01:30:00.000Z',
      end,
    ]);
    assert.deepEqual(firstOrSecondWords('01:30'), {
      first: 'The first 01:30',
      second: 'The second 01:30',
    });
  });

  it('asks which end, on the same day and after midnight', () => {
    for (const result of [times(DAY, '00:30', '01:30'), times('2027-10-30', '22:00', '01:30')]) {
      assert.equal(result.kind === 'ask' && result.about, 'end');
    }
    const start = '2027-10-30T21:00:00.000Z';
    assert.deepEqual(moments(times('2027-10-30', '22:00', '01:30', { whichEnd: 'first' })), [
      start,
      '2027-10-31T00:30:00.000Z',
    ]);
    assert.deepEqual(moments(times('2027-10-30', '22:00', '01:30', { whichEnd: 'second' })), [
      start,
      '2027-10-31T01:30:00.000Z',
    ]);
  });

  it('does not ask about an end when only one of the two is after the start', () => {
    assert.deepEqual(moments(times(DAY, '01:15', '01:45', { whichStart: 'second' })), [
      '2027-10-31T01:15:00.000Z',
      '2027-10-31T01:45:00.000Z',
    ]);
  });

  it('asks about both when both are possible', () => {
    const result = times(DAY, '01:15', '01:45', { whichStart: 'first' });
    assert.equal(result.kind === 'ask' && result.about, 'end');
  });

  it('from the first 01:45 to 01:15 is half an hour, not nearly a day', () => {
    assert.deepEqual(moments(times(DAY, '01:45', '01:15', { whichStart: 'first' })), [
      '2027-10-31T00:45:00.000Z',
      '2027-10-31T01:15:00.000Z',
    ]);
  });

  it('from the first 01:30 to the second 01:30 is one hour', () => {
    const asks = times(DAY, '01:30', '01:30');
    assert.equal(asks.kind === 'ask' && asks.about, 'start');
    const result = times(DAY, '01:30', '01:30', { whichStart: 'first' });
    assert.deepEqual(moments(result), ['2027-10-31T00:30:00.000Z', '2027-10-31T01:30:00.000Z']);
    assert.equal(
      result.kind === 'ready' && result.line,
      'Sun 31 Oct 2027, the first 01:30 to the second 01:30, UK time',
    );
  });

  it('other equal times are still refused', () => {
    const refused = { kind: 'refused', words: MESSAGES.sameTimes };
    assert.deepEqual(times(DAY, '01:30', '01:30', { whichStart: 'second' }), refused);
    assert.deepEqual(times(DAY, '09:00', '09:00'), refused);
    assert.deepEqual(times('2027-10-30', '01:30', '01:30'), refused);
    assert.deepEqual(times('2026-12-30', '09:00', '09:00'), refused);
  });

  it('counts 24 hours in real hours', () => {
    // 08:00 to 07:30 on the clock is 24 and a half hours that night.
    assert.deepEqual(times('2027-10-30', '08:00', '07:30'), {
      kind: 'refused',
      words: MESSAGES.tooLong,
    });
    assert.deepEqual(moments(times('2027-10-30', '08:00', '07:00')), [
      '2027-10-30T07:00:00.000Z',
      '2027-10-31T07:00:00.000Z',
    ]);
  });
});

describe('what is missing or wrong', () => {
  const GOOD: Typed = {
    clientId: CLIENT,
    memberId: CARER,
    day: '2026-12-30',
    start: '09:00',
    end: '10:00',
    whichStart: null,
    whichEnd: null,
  };

  it('says what to choose', () => {
    const wrong: [Partial<Typed>, string][] = [
      [{ clientId: '' }, MESSAGES.chooseClient],
      [{ memberId: '' }, MESSAGES.choosePerson],
      [{ day: '' }, MESSAGES.chooseDay],
      [{ day: '2027-02-30' }, MESSAGES.chooseDay],
      [{ start: '' }, MESSAGES.chooseTimes],
      [{ end: '' }, MESSAGES.chooseTimes],
      [{ end: '09:00' }, MESSAGES.sameTimes],
    ];
    for (const [changes, words] of wrong) {
      assert.deepEqual(checkForm({ ...GOOD, ...changes }, UK, LONG_AGO), { kind: 'refused', words });
    }
    assert.equal(checkForm(GOOD, UK, LONG_AGO).kind, 'ready');
  });

  it('never guesses a time zone', () => {
    assert.equal(checkForm(GOOD, '', LONG_AGO).kind, 'refused');
  });
});

describe('in the past', () => {
  const start = Date.parse('2026-12-30T09:00:00Z');
  const past = (now: number) => {
    const result = times('2026-12-30', '09:00', '10:00', {}, now);
    return result.kind === 'ready' && result.inThePast;
  };

  it('is a visit whose start has passed', () => {
    assert.equal(past(start - 1), false);
    assert.equal(past(start), false);
    assert.equal(past(start + 1), true);
  });
});

describe('the choices', () => {
  const person = (id: string, status: string, name: string | null = 'Fake Person') => ({
    membership_id: id,
    full_name: name,
    status,
    role: 'carer',
  });

  it('offers active people only, the manager too, in the server\'s order', () => {
    const team = [
      person(MANAGER, 'active', 'Owner B'),
      person(CARER, 'active', null),
      person(CLIENT, 'deactivated'),
      person(CLIENT, 'invited'),
    ];
    assert.deepEqual(readTeam(team), [
      { id: MANAGER, name: 'Owner B' },
      { id: CARER, name: null },
    ]);
  });

  // my_team() always gives the caller too. Nobody at all means: no access, or
  // an answer that got lost on the way.
  it('does not take an empty team for an answer', () => {
    assert.equal(readTeam([]), null);
    assert.deepEqual(
      readTeam([{ membership_id: CARER, full_name: null, status: 'deactivated' }]),
      [],
    );
  });

  it('reads the clients, also none', () => {
    const clients = [{ client_id: CLIENT, display_name: 'Test Client B3' }];
    assert.deepEqual(readClients({ clients }), [{ id: CLIENT, name: 'Test Client B3' }]);
    assert.deepEqual(readClients({ clients: [] }), []);
  });

  it('never makes an empty list of an answer it does not understand', () => {
    const wrongClients = [
      null,
      [],
      {},
      { clients: null },
      { clients: [{ client_id: CLIENT }] },
      { clients: [{ client_id: 'abc', display_name: 'x' }] },
    ];
    for (const answer of wrongClients) assert.equal(readClients(answer), null);
    const wrongTeams = [null, {}, [null], [{ status: 'active' }], [{ ...person(CARER, 'active'), full_name: 5 }]];
    for (const answer of wrongTeams) assert.equal(readTeam(answer), null);
  });
});

describe('the questions of the form', () => {
  const typed = (more: Partial<Typed>): Typed => ({
    clientId: '',
    memberId: '',
    day: '2027-10-31',
    start: '01:30',
    end: '03:00',
    whichStart: null,
    whichEnd: null,
    ...more,
  });
  const asked = (more: Partial<Typed>) => {
    const { start, end } = questionsAbout(typed(more), UK);
    return [start?.clock ?? null, end?.clock ?? null];
  };

  it('a question stays after it is answered, so that the answer can be changed', () => {
    assert.deepEqual(asked({}), ['01:30', null]);
    assert.deepEqual(asked({ whichStart: 'second' }), ['01:30', null]);
    assert.match(questionsAbout(typed({}), UK).start?.words ?? '', /^01:30 happens twice on /);
  });

  it('asks about the end only when it is not clear', () => {
    assert.deepEqual(asked({ start: '00:30', end: '01:15' }), [null, '01:15']);
    assert.deepEqual(asked({ start: '00:30', end: '01:15', whichEnd: 'first' }), [null, '01:15']);
    // The start first: which end is meant depends on it.
    assert.deepEqual(asked({ start: '01:10', end: '01:45' }), ['01:10', null]);
    assert.deepEqual(asked({ start: '01:10', end: '01:45', whichStart: 'first' }), ['01:10', '01:45']);
    assert.deepEqual(asked({ start: '01:10', end: '01:45', whichStart: 'second' }), ['01:10', null]);
  });

  it('asks nothing on other days, or while something is missing', () => {
    assert.deepEqual(asked({ day: '2027-10-30' }), [null, null]);
    assert.deepEqual(asked({ start: '' }), [null, null]);
    assert.deepEqual(asked({ day: '' }), [null, null]);
  });
});

describe('a change in the form', () => {
  const answered: Typed = {
    clientId: CLIENT,
    memberId: CARER,
    day: '2027-10-31',
    start: '01:10',
    end: '01:45',
    whichStart: 'first',
    whichEnd: 'second',
  };
  const which = (part: Partial<Typed>) => {
    const { whichStart, whichEnd } = changed(answered, part);
    return [whichStart, whichEnd];
  };

  it('another day or time forgets which one was meant', () => {
    assert.deepEqual(which({ day: '2028-10-29' }), [null, null]);
    assert.deepEqual(which({ start: '01:15' }), [null, null]);
    assert.deepEqual(which({ end: '01:50' }), [null, null]);
  });

  it('another start of the two forgets which end was meant', () => {
    assert.deepEqual(which({ whichStart: 'second' }), ['second', null]);
    assert.deepEqual(which({ whichEnd: 'first' }), ['first', 'first']);
  });

  it('another client or person changes nothing else', () => {
    assert.deepEqual(changed(answered, { clientId: MANAGER }), { ...answered, clientId: MANAGER });
    assert.deepEqual(which({ memberId: MANAGER }), ['first', 'second']);
  });
});
