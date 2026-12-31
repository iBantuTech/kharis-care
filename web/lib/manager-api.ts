// Every call to the database, and nothing else makes one (Task 19b).
//
// Client data comes only from the three functions that write a line in the log:
// list_visits, read_visit and list_clients_to_schedule. The tables behind them
// are never read directly: most would give the manager's OWN rows without an
// error, which looks like an answer and is wrong. Allowed besides: my_team, the
// person's own membership, the agency's name and time zone, and whether the
// role may use the dashboard. tests/guards.test.ts holds the list, so the names
// must be written out in the call.
//
// One question is one call: nothing here asks twice.
//
// null means: show nothing. The view was closed, or this tab is on its way to
// the start address. Everything else has words to show (call-result.ts).
//
// Never put an answer, an argument or the server's text in an error, a log or a
// report. Tested in web/tests/manager-api.test.ts.

import type { SupabaseClient } from '@supabase/supabase-js';

import { type Choice, readClients, readTeam } from './add-visit-rules.ts';
import {
  type AddResult,
  addResult,
  type Problem,
  readResult,
  type ReadResult,
  type Reply,
} from './call-result.ts';
import { isRealDay, isRealZone } from './dates.ts';
import type { SignIn, TurnAway } from './sign-in.ts';
import { type DayView, isVisitId, readDay, readVisit, type VisitView } from './visit-view.ts';
import { MESSAGES } from './words.ts';

const LIMIT_MS = 30_000;

// The roles that the read functions let in.
const MANAGER_ROLES = ['coordinator', 'registered_manager', 'admin'];

export type Me = { userId: string; agencyId: string; name: string | null; agencyName: string };

export type FormChoices = { clients: Choice[]; people: Choice[]; zone: string };

export type NewVisit = { clientId: string; memberId: string; start: number; end: number };

// stop: ends when the view is closed.
export type ManagerApi = {
  // Who is signed in, and may they be here? For a clear text only: the real
  // protection is in the database. A person who may not is signed out.
  whoAmI(stop: AbortSignal): Promise<ReadResult<Me> | null>;
  // null: today, as the server sees it.
  readDay(day: string | null, stop: AbortSignal): Promise<ReadResult<DayView> | null>;
  readVisit(visitId: string, stop: AbortSignal): Promise<ReadResult<VisitView> | null>;
  readFormChoices(
    agencyId: string,
    stop: AbortSignal,
  ): Promise<ReadResult<FormChoices> | null>;
  // No stop: leaving the page must not end it halfway. The same visit pressed
  // twice is sent once. Another visit always gets a call of its own.
  addVisit(visit: NewVisit): Promise<AddResult | null>;
};

// For a call that failed in a way we do not know: which one, and a short code.
export type Report = (call: string, code: string) => void;

// What the Supabase package gives back.
type Answer = {
  status: number;
  data: unknown;
  error: { code?: string; message?: string } | null;
};
type Question = { abortSignal(signal: AbortSignal): PromiseLike<Answer> };

type Row = Record<string, unknown>;

// The rows of a plain read, or null when they are not rows.
function rowsOf(data: unknown): Row[] | null {
  if (!Array.isArray(data)) return null;
  return data.every((row) => typeof row === 'object' && row !== null) ? data : null;
}

const isText = (value: unknown): value is string => typeof value === 'string' && value !== '';

function readZone(data: unknown): string | null {
  const rows = rowsOf(data);
  const zone = rows?.length === 1 ? rows[0].time_zone : null;
  return isRealZone(zone) ? zone : null;
}

const notAsked = (words: string): Problem => ({ kind: 'refused', words, leave: null });

export function createManagerApi(
  signIn: SignIn<SupabaseClient>,
  report: Report,
  now: () => number = Date.now,
  limitMs = LIMIT_MS,
): ManagerApi {
  // One call, from the sign-in to the answer.
  async function send(
    question: (connection: SupabaseClient, userId: string) => Question,
    view: AbortSignal | null,
  ): Promise<Reply | null> {
    const ready = await signIn.ready();
    // It may have waited until a hidden tab was looked at.
    if (view?.aborted) return null;
    if (ready.kind === 'not_sent') {
      return ready.why === 'sign_in_ended' ? null : { kind: 'not_sent', why: ready.why };
    }
    const limit = AbortSignal.timeout(limitMs);
    const stop = view ? AbortSignal.any([view, limit]) : limit;
    let reply: Reply;
    try {
      const { status, data, error } = await question(ready.connection, ready.userId).abortSignal(
        stop,
      );
      reply =
        status === 0
          ? { kind: limit.aborted ? 'timed_out' : 'no_connection' }
          : {
              kind: 'answered',
              status,
              data,
              error: error && { code: error.code ?? '', message: error.message ?? '' },
            };
    } catch {
      reply = { kind: limit.aborted ? 'timed_out' : 'no_connection' };
    }
    // Still the same sign-in, and still the same view?
    return signIn.check() && !view?.aborted ? reply : null;
  }

  function reportUnknown(call: string, reply: Reply): void {
    const code = reply.kind === 'answered' && reply.error ? reply.error.code : 'not understood';
    // Codes only: PGRST301, 42501.
    report(call, /^[A-Z0-9]{5,8}$/.test(code) || code === 'not understood' ? code : 'no code');
  }

  function turnAway(why: TurnAway): null {
    void signIn.turnAway(why);
    return null;
  }

  async function read<T>(
    call: string,
    question: (connection: SupabaseClient, userId: string) => Question,
    understand: (data: unknown) => T | null,
    view: AbortSignal,
  ): Promise<ReadResult<T> | null> {
    const reply = await send(question, view);
    if (reply === null) return null;
    const result = readResult(reply, understand);
    if (result.kind === 'unknown') reportUnknown(call, reply);
    return result.kind !== 'data' && result.leave ? turnAway(result.leave) : result;
  }

  async function whoAmI(stop: AbortSignal): Promise<ReadResult<Me> | null> {
    // Not the words of a page: nothing was asked for yet.
    const notChecked = (problem: Problem): Problem => ({
      ...problem,
      words:
        problem.kind === 'no_connection' ? MESSAGES.notCheckedNoConnection : MESSAGES.notChecked,
    });

    let userId = '';
    const own = await read(
      'memberships',
      (connection, id) => {
        userId = id;
        return connection
          .from('memberships')
          .select('agency_id, full_name, role, status')
          .eq('user_id', id);
      },
      rowsOf,
      stop,
    );
    if (own === null) return null;
    if (own.kind !== 'data') return notChecked(own);
    // The database shows a deactivated person no row at all.
    const [me] = own.data;
    if (me?.status !== 'active') return turnAway('not_active');
    if (me.role === 'carer') return turnAway('not_for_carers');
    const { agency_id: agencyId, role } = me;
    const unknown: Problem = { kind: 'unknown', words: MESSAGES.notChecked, leave: null };
    if (!isText(agencyId) || !isText(role) || !MANAGER_ROLES.includes(role)) return unknown;

    const [agency, allowed] = await Promise.all([
      read(
        'agencies',
        (connection) => connection.from('agencies').select('name').eq('id', agencyId),
        rowsOf,
        stop,
      ),
      read(
        'role_surface_settings',
        (connection) =>
          connection
            .from('role_surface_settings')
            .select('allow_dashboard')
            .eq('agency_id', agencyId)
            .eq('role', role),
        rowsOf,
        stop,
      ),
    ]);
    if (agency === null || allowed === null) return null;
    if (allowed.kind !== 'data') return notChecked(allowed);
    if (agency.kind !== 'data') return notChecked(agency);
    const mayEnter = allowed.data[0]?.allow_dashboard;
    if (mayEnter === false) return turnAway('dashboard_off');
    const agencyName = agency.data[0]?.name;
    // Not known is not a way in.
    if (mayEnter !== true || !isText(agencyName)) return unknown;
    const name = isText(me.full_name) ? me.full_name : null;
    return { kind: 'data', data: { userId, agencyId, name, agencyName } };
  }

  async function readFormChoices(
    agencyId: string,
    stop: AbortSignal,
  ): Promise<ReadResult<FormChoices> | null> {
    const [clients, people, zone] = await Promise.all([
      read(
        'list_clients_to_schedule',
        (connection) => connection.rpc('list_clients_to_schedule'),
        readClients,
        stop,
      ),
      read('my_team', (connection) => connection.rpc('my_team'), readTeam, stop),
      read(
        'agencies',
        (connection) => connection.from('agencies').select('time_zone').eq('id', agencyId),
        readZone,
        stop,
      ),
    ]);
    if (clients === null || people === null || zone === null) return null;
    if (clients.kind !== 'data') return clients;
    if (people.kind !== 'data') return people;
    if (zone.kind !== 'data') return zone;
    return {
      kind: 'data',
      data: { clients: clients.data, people: people.data, zone: zone.data },
    };
  }

  async function sendVisit(visit: NewVisit): Promise<AddResult | null> {
    // Until the answer is here, so that a sign-out can say "check the list".
    const result = await signIn.whileAdding(async () => {
      const reply = await send(
        (connection) =>
          connection.rpc('add_visit', {
            p_client_id: visit.clientId,
            p_assigned_member_id: visit.memberId,
            p_planned_start: new Date(visit.start).toISOString(),
            p_planned_end: new Date(visit.end).toISOString(),
          }),
        null,
      );
      if (reply === null) return null;
      const added = addResult(reply, (data) => (isVisitId(data) ? data : null));
      if (added.kind === 'unknown') reportUnknown('add_visit', reply);
      return added;
    });
    return result?.kind === 'not_added' && result.leave ? turnAway(result.leave) : result;
  }

  // The visits that are being sent now, by everything the manager chose.
  const sending = new Map<string, Promise<AddResult | null>>();

  return {
    whoAmI,

    async readDay(day, stop) {
      if (day !== null && !isRealDay(day)) return notAsked(MESSAGES.wrongDay);
      return read(
        'list_visits',
        (connection) => connection.rpc('list_visits', day === null ? {} : { p_from: day }),
        (data) => readDay(data, day, now()),
        stop,
      );
    },

    async readVisit(visitId, stop) {
      if (!isVisitId(visitId)) return notAsked(MESSAGES.wrongVisit);
      return read(
        'read_visit',
        (connection) => connection.rpc('read_visit', { p_visit_id: visitId }),
        (data) => readVisit(data, visitId, now()),
        stop,
      );
    },

    readFormChoices,

    addVisit(visit) {
      const key = JSON.stringify([visit.clientId, visit.memberId, visit.start, visit.end]);
      const running = sending.get(key);
      if (running) return running;
      const result = sendVisit(visit).finally(() => sending.delete(key));
      sending.set(key, result);
      return result;
    },
  };
}
