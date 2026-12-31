// A fake Supabase for the sign-in tests: people, sessions, tokens. It stands
// where the network is, so the real Supabase package runs. No test in here.
//
// A renewal token works once, as on the real server without its 10 seconds of
// grace: that is the strictest case.

type What = 'password' | 'renew' | 'logout' | 'rpc';
type How = 'normal' | 'refused' | 'too_many' | 'login_page' | 'offline' | 'never';

const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString('base64url');

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });

const problem = (status: number, code: string) => json({ code: status, error_code: code, msg: 'x' }, status);

export function createFakeServer() {
  // access: every token that still works. An older one of the same session does,
  // until its hour is over.
  type Session = { who: string; access: string[]; refresh: string };
  const sessions = new Set<Session>();
  const requests: string[] = [];
  const counts: Record<What, number> = { password: 0, renew: 0, logout: 0, rpc: 0 };
  const planned = new Map<What, { how: How; times: number }>();
  const held = new Map<What, Promise<void>>();
  let order: 'refusal first' | 'refusal last' = 'refusal last';
  let number = 0;

  function fill(session: Session): Session {
    number += 1;
    const exp = Math.floor(Date.now() / 1000) + 3600;
    session.access.push(`${encode({ alg: 'none' })}.${encode({ exp, number })}.fake`);
    session.refresh = `refresh-${number}`;
    return session;
  }

  function open(who: string): Session {
    const session = fill({ who, access: [], refresh: '' });
    sessions.add(session);
    return session;
  }

  const answer = ({ who, access, refresh }: Session) =>
    json({
      access_token: access.at(-1),
      refresh_token: refresh,
      token_type: 'bearer',
      expires_in: 3600,
      user: { id: `user-${who}`, email: `${who}@test.local` },
    });

  function handle(what: What, body: Record<string, string>, token: string): Response {
    const byAccess = [...sessions].find((one) => one.access.includes(token));
    if (what === 'password') {
      if (body.password !== 'right') return problem(400, 'invalid_credentials');
      return answer(open(body.email.split('@')[0]));
    }
    if (what === 'renew') {
      const session = [...sessions].find((one) => one.refresh === body.refresh_token);
      return session ? answer(fill(session)) : problem(400, 'refresh_token_already_used');
    }
    if (what === 'logout') {
      if (byAccess) sessions.delete(byAccess);
      return new Response(null, { status: 204 });
    }
    return byAccess ? json(`visits of ${byAccess.who}`) : json({ code: 'PGRST301', message: 'x' }, 401);
  }

  function unusual(how: How): Response | null {
    if (how === 'refused') return problem(400, 'session_not_found');
    if (how === 'too_many') return problem(429, 'over_request_rate_limit');
    if (how === 'login_page') return new Response('<html>', { status: 200 });
    if (how === 'offline') throw new TypeError('no network');
    return null;
  }

  // The question ends when the caller gives up, as with a real network.
  const until = <T>(work: Promise<T>, stop?: AbortSignal | null) =>
    new Promise<T>((resolve, reject) => {
      stop?.addEventListener('abort', () => reject(new DOMException('stopped', 'AbortError')));
      work.then(resolve, reject);
    });

  const send: typeof fetch = async (input, init) => {
    const url = new URL(String(input));
    const what: What = url.pathname.endsWith('/logout')
      ? 'logout'
      : url.searchParams.get('grant_type') === 'password'
        ? 'password'
        : url.searchParams.get('grant_type') === 'refresh_token'
          ? 'renew'
          : 'rpc';
    requests.push(`${init?.method} ${url.pathname}${url.search}`);
    counts[what] += 1;

    const plan = planned.get(what);
    if (plan) {
      plan.times -= 1;
      if (plan.times <= 0) planned.delete(what);
      if (plan.how === 'never') return until(new Promise<Response>(() => {}), init?.signal);
      const response = unusual(plan.how);
      if (response) return response;
    }

    const wait = held.get(what);
    held.delete(what);
    const body = typeof init?.body === 'string' ? JSON.parse(init.body) : {};
    const token = (new Headers(init?.headers).get('Authorization') ?? '').replace('Bearer ', '');
    // A held renewal is answered later, but the server has done its work.
    const response = what === 'renew' || what === 'rpc' ? handle(what, body, token) : null;
    if (wait) await until(wait, init?.signal);
    const result = response ?? handle(what, body, token);
    const refused = result.status === 400;
    if (what === 'renew' && refused === (order === 'refusal last')) {
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    return result;
  };

  return {
    fetch: send,
    // "POST /auth/v1/logout?scope=local", oldest first.
    requests,
    count: (what: What) => counts[what],
    // Whose sessions are open.
    openSessions: () => [...sessions].map((one) => one.who).sort(),
    signInOnPhone: (who: string) => void open(who),
    // Every access token stops working; the renewal tokens still work.
    expireAccess: () => {
      for (const session of sessions) session.access = [];
    },
    // What the next questions get; the package asks again by itself when it
    // hears nothing, so say how many times.
    answerNext: (what: What, how: How, times = 1) => {
      if (how === 'normal') planned.delete(what);
      else planned.set(what, { how, times });
    },
    // The next answer waits until the returned function is called.
    holdNext: (what: What): (() => void) => {
      let release = () => {};
      held.set(what, new Promise<void>((resolve) => (release = resolve)));
      return release;
    },
    // When two renewals are asked at once: which answer comes first.
    renewalOrder: (value: typeof order) => {
      order = value;
    },
  };
}

export type FakeServer = ReturnType<typeof createFakeServer>;
