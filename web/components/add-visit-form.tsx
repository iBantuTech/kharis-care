'use client';

// The small form that adds a visit (Task 19b). The day and the times are the
// agency's. The rules are in lib/add-visit-rules.ts.
//
// The whole plan stands in words above the button and follows every change.
// What became of the visit is shown above the page (adding-panel.tsx), so that
// it is not lost when somebody leaves the form.

import Link from 'next/link';
import { useSearchParams } from 'next/navigation';
import { type MouseEvent, type ReactNode, useCallback, useRef, useState } from 'react';

import {
  changed,
  checkForm,
  type Choice,
  type Question,
  questionsAbout,
  type Typed,
  type Which,
} from '@/lib/add-visit-rules';
import { dayAddress, dayInAddress } from '@/lib/addresses';
import { dayIn, isRealDay } from '@/lib/dates';
import type { FormChoices } from '@/lib/manager-api';
import { firstOrSecondWords, MESSAGES, planWords } from '@/lib/words';

import { useSession } from './session-gate';
import { Button, FIELD, LINK, Notice, PageBody, Problem } from './ui';
import { useView } from './use-view';
import { ViewStatus } from './view-status';

export function AddVisit() {
  const { me, api } = useSession();
  const { view, refresh } = useView(
    useCallback((stop: AbortSignal) => api.readFormChoices(me.agencyId, stop), [api, me.agencyId]),
  );
  const asked = dayInAddress(useSearchParams().toString());
  const from = isRealDay(asked) ? asked : null;

  return (
    <PageBody>
      <Link href={dayAddress(from)} prefetch={false} className={LINK}>
        Back to the list
      </Link>
      <h1 className="my-4 text-2xl font-semibold">Add a visit</h1>
      <ViewStatus view={view} refresh={refresh} />
      {view.kind === 'data' && (
        <Form choices={view.data} firstDay={from ?? dayIn(view.at, view.data.zone)} />
      )}
    </PageBody>
  );
}

// open: can be filled in. closed: we do not know if the visit was added.
type Phase = 'open' | 'sending' | 'closed';

function Form({ choices, firstDay }: { choices: FormChoices; firstDay: string }) {
  const { adding } = useSession();
  const { clients, people, zone } = choices;
  // Nobody is chosen in advance: the wrong one would be sent by accident.
  const [typed, setTyped] = useState<Typed>({
    clientId: '',
    memberId: '',
    day: firstDay,
    start: '',
    end: '',
    whichStart: null,
    whichEnd: null,
  });
  const [phase, setPhase] = useState<Phase>('open');
  // Set in the press itself: React draws the button "off" a moment later.
  const running = useRef(false);
  // The button was pressed with something missing.
  const [missing, setMissing] = useState(false);
  const [askPast, setAskPast] = useState(false);

  if (clients.length === 0) return <Notice>{MESSAGES.noClients}</Notice>;
  if (people.length === 0) return <Notice>{MESSAGES.noPeople}</Notice>;

  // Every change takes the question about the past back: it was about another
  // plan.
  function change(part: Partial<Typed>) {
    setTyped((last) => changed(last, part));
    setMissing(false);
    setAskPast(false);
  }

  const nameOf = (list: Choice[], id: string) => list.find((one) => one.id === id)?.name ?? null;
  const planOf = (times: string) =>
    planWords(nameOf(clients, typed.clientId), nameOf(people, typed.memberId), times);

  async function add(anyway: boolean) {
    if (running.current) return;
    const checked = checkForm(typed, zone, Date.now());
    if (checked.kind !== 'ready') return setMissing(true);
    if (checked.inThePast && !anyway) return setAskPast(true);

    running.current = true;
    setPhase('sending');
    setAskPast(false);
    const { clientId, memberId, day } = typed;
    const visit = { clientId, memberId, start: checked.start, end: checked.end };
    const result = await adding.send(visit, planOf(checked.line), day);
    // Not known: this form sends nothing more. null: this tab is leaving.
    if (result === 'unknown' || result === null) return setPhase('closed');
    // Added: the next one starts without a client and a person.
    if (result === 'added') change({ clientId: '', memberId: '', start: '', end: '' });
    running.current = false;
    setPhase('open');
  }

  // Whether it is in the past is asked at the press, with the time of then.
  const now = checkForm(typed, zone, 0);
  const questions = questionsAbout(typed, zone);
  const off = phase !== 'open';

  return (
    <form
      autoComplete="off"
      className="max-w-md"
      onSubmit={(event) => {
        event.preventDefault();
        void add(false);
      }}
    >
      <fieldset disabled={off} className="space-y-4">
        <Choose
          name="Client"
          list={clients}
          value={typed.clientId}
          choose={(clientId) => change({ clientId })}
        />
        <Choose
          name="Who does the visit"
          list={people}
          value={typed.memberId}
          choose={(memberId) => change({ memberId })}
        />
        <Field name="Date">
          <input
            type="date"
            className={FIELD}
            value={typed.day}
            onChange={(event) => change({ day: event.target.value })}
          />
        </Field>
        <Field name="Start">
          <input
            type="time"
            className={FIELD}
            value={typed.start}
            onChange={(event) => change({ start: event.target.value })}
          />
        </Field>
        {questions.start && (
          <WhichOne
            question={questions.start}
            value={typed.whichStart}
            choose={(whichStart) => change({ whichStart })}
          />
        )}
        <Field name="End">
          <input
            type="time"
            className={FIELD}
            value={typed.end}
            onChange={(event) => change({ end: event.target.value })}
          />
        </Field>
        {questions.end && (
          <WhichOne
            question={questions.end}
            value={typed.whichEnd}
            choose={(whichEnd) => change({ whichEnd })}
          />
        )}
      </fieldset>

      {phase === 'closed' ? (
        <div className="mt-6">
          <Notice>{MESSAGES.formClosed}</Notice>
        </div>
      ) : (
        <>
          <p role="status" className="mt-6 wrap-anywhere">
            {now.kind === 'ready' ? planOf(now.line) : !missing && now.words}
          </p>
          <Problem>{missing && now.kind !== 'ready' && now.words}</Problem>
          <div className="mt-4">
            {/* Not "disabled": the keyboard would lose its place. */}
            <Button type="submit" aria-disabled={off || askPast}>
              {off ? MESSAGES.sending : 'Add the visit'}
            </Button>
          </div>
          <div role="alert" className="mt-4">
            {askPast && (
              <div ref={bringIntoView}>
                <p className="mb-4 font-medium">{MESSAGES.inThePast}</p>
                <div className="flex flex-wrap gap-4">
                  <Button
                    look="quiet"
                    onClick={(event) => {
                      if (!isSecondClick(event)) setAskPast(false);
                    }}
                  >
                    {MESSAGES.goBack}
                  </Button>
                  <Button
                    look="quiet"
                    onClick={(event) => {
                      if (!isSecondClick(event)) void add(true);
                    }}
                  >
                    {MESSAGES.addAnyway}
                  </Button>
                </div>
              </div>
            )}
          </div>
        </>
      )}
    </form>
  );
}

// The second half of a double click on "Add the visit" must not answer the
// question: the page may have moved under the mouse. The keyboard gives 0.
const isSecondClick = (event: MouseEvent) => event.detail >= 2;

// In a low window the question would be below the edge.
function bringIntoView(question: HTMLDivElement | null): void {
  question?.scrollIntoView({ block: 'nearest' });
}

function Field({ name, children }: { name: string; children: ReactNode }) {
  return (
    <label className="block">
      {name}
      {children}
    </label>
  );
}

function Choose({
  name,
  list,
  value,
  choose,
}: {
  name: string;
  list: Choice[];
  value: string;
  choose: (id: string) => void;
}) {
  return (
    <Field name={name}>
      <select className={FIELD} value={value} onChange={(event) => choose(event.target.value)}>
        <option value="">Choose...</option>
        {list.map((one) => (
          <option key={one.id} value={one.id}>
            {one.name ?? MESSAGES.noName}
          </option>
        ))}
      </select>
    </Field>
  );
}

// A time that happens twice, on the night the clocks go back.
function WhichOne({
  question,
  value,
  choose,
}: {
  question: Question;
  value: Which;
  choose: (which: Which) => void;
}) {
  const words = firstOrSecondWords(question.clock);
  return (
    <fieldset className="rounded border border-gray-400 p-3">
      <legend className="px-1">{question.words}</legend>
      {(['first', 'second'] as const).map((which) => (
        <label key={which} className="mr-6 inline-flex items-center gap-2">
          <input
            type="radio"
            className="size-4"
            checked={value === which}
            onChange={() => choose(which)}
          />
          {words[which]}
        </label>
      ))}
    </fieldset>
  );
}
