// Stands between the Supabase client and the network, for ONE request only:
// the renewal of the sign-in (Task 14b).
//
// Why: when a renewal fails with anything that is not "no network" or a server
// error (5xx), auth-js deletes the session from the phone, also for a Wi-Fi
// login page or "too many requests". So an answer that is not a clear yes or a
// clear refusal is reported to the library as "no answer": it then keeps the
// session and tries again later. What counts as clear: session-rules.ts.
//
// Every other request, signing in with a password included, passes through
// untouched. Never log here. A request's or an answer's content must never
// get into an error or a result: both hold tokens.
// Tested in mobile/tests/renewal-filter.test.ts, with the real library.

import { sortRenewalAnswer } from './session-rules.ts';

// How long one renewal may take. React Native sets no limit of its own.
const RENEWAL_LIMIT_MS = 15_000;

// After an unclear answer from a server, nothing is sent for this long: the
// library alone would ask about 8 times in 25 seconds.
const PAUSE_MS = 30_000;

// How long whileSigningOut() may hold back renewals. A sign-out that hangs
// must not end the session of whoever signs in next.
const SIGN_OUT_LIMIT_MS = 10_000;

// What came of a renewal that was really sent. Ids, codes and numbers only.
export type RenewalResult =
  | { kind: 'renewed' }
  | { kind: 'refused'; code: string }
  // A server answered, but not with a yes or a clear refusal.
  | { kind: 'unclear'; code: string | null; status: number }
  // No network, or no answer in time.
  | { kind: 'no_answer' };

type Fetch = typeof fetch;

export type RenewalFilter = {
  // For createClient: { global: { fetch } }.
  fetch: Fetch;
  // Runs the carer's own sign-out. Meanwhile a renewal that is under way or
  // paused ends at once, so signing out never waits for it. Not for anything
  // else: the library removes an expired session when this is used. Call it
  // only once nothing can stop the sign-out any more. It holds renewals back
  // for 10 seconds at most, also when the work never finishes.
  whileSigningOut: <T>(work: () => Promise<T>) => Promise<T>;
  // Is the server there? While it is not, a renewal waits here instead of
  // failing: the library asks once by itself when the app opens, and a failure
  // would start its 60-second wait. One already sent is never cut off.
  setServerThere: (there: boolean) => void;
};

// Why an attempt ended before its answer.
type Stop = 'signing_out' | 'time_limit';

export function isRenewal(input: Parameters<Fetch>[0]): boolean {
  const url = typeof input === 'string' ? input : 'url' in input ? input.url : input.href;
  return /\/token\?(?:[^#]*&)?grant_type=refresh_token(?:[&#]|$)/.test(url);
}

function parseJson(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

// The library reads every error thrown here as "no network". Fixed words only.
const notConfirmed = () => new TypeError('Renewal not confirmed');

// Tells the library to stop trying, because the carer is signing out.
const signingOutAnswer = () =>
  new Response(JSON.stringify({ code: 400, error_code: 'session_not_found', msg: 'Signing out' }), {
    status: 400,
    headers: { 'Content-Type': 'application/json' },
  });

// send: the real fetch. onResult: called once for each renewal really sent,
// never for one stopped by the pause or by signing out.
// serverThere: false when that is not known yet (the app has just opened).
export function createRenewalFilter(
  send: Fetch,
  onResult: (result: RenewalResult) => void,
  serverThere = true,
): RenewalFilter {
  let pausedUntil = 0;
  let signOuts = 0;
  const stopForSignOut = new Set<() => void>();
  let whenThere: (() => void)[] = [];

  function report(result: RenewalResult): void {
    try {
      onResult(result);
    } catch {
      // Reporting must never decide what happens to the session.
    }
  }

  // Waits for the work, for at most limitMs (null: no limit) and only until a
  // sign-out starts.
  function until<T>(work: Promise<T>, limitMs: number | null): Promise<T | Stop> {
    return new Promise((resolve, reject) => {
      const stop = (why: Stop) => {
        tidy();
        resolve(why);
      };
      const timer =
        limitMs === null ? undefined : setTimeout(() => stop('time_limit'), limitMs);
      const signOutStarted = () => stop('signing_out');
      const tidy = () => {
        clearTimeout(timer);
        stopForSignOut.delete(signOutStarted);
      };
      stopForSignOut.add(signOutStarted);
      work.then(
        (value) => {
          tidy();
          resolve(value);
        },
        (error) => {
          tidy();
          reject(error);
        },
      );
    });
  }

  async function renew(...[input, init]: Parameters<Fetch>): Promise<Response> {
    if (signOuts > 0) return signingOutAnswer();

    while (!serverThere) {
      const why = await until(new Promise<void>((resolve) => whenThere.push(resolve)), null);
      if (why === 'signing_out') return signingOutAnswer();
    }

    const pauseLeft = Math.min(pausedUntil - Date.now(), PAUSE_MS);
    if (pauseLeft > 0) {
      // Waits here instead of failing at once, which would only make the
      // library ask again and again. Nothing is sent, nothing is counted.
      const why = await until(new Promise<never>(() => {}), pauseLeft);
      if (why === 'signing_out') return signingOutAnswer();
      // Waited out: the next attempt is sent, also when the phone's clock was
      // moved back meanwhile.
      pausedUntil = 0;
      throw notConfirmed();
    }

    const abort = new AbortController();
    let response: Response;
    let text: string;
    try {
      const answer = await until(
        // The limit covers reading the body too.
        (async () => {
          const reply = await send(input, { ...init, signal: abort.signal });
          return { reply, body: await reply.text() };
        })(),
        RENEWAL_LIMIT_MS,
      );
      if (answer === 'signing_out') {
        abort.abort();
        return signingOutAnswer();
      }
      if (answer === 'time_limit') {
        abort.abort();
        throw notConfirmed();
      }
      response = answer.reply;
      text = answer.body;
    } catch {
      // The original error is left out on purpose.
      report({ kind: 'no_answer' });
      throw notConfirmed();
    }

    const { status, statusText, headers } = response;
    const answer = sortRenewalAnswer(status, parseJson(text));
    if (answer.kind === 'later') {
      pausedUntil = Date.now() + PAUSE_MS;
      report({ kind: 'unclear', code: answer.code, status });
      throw notConfirmed();
    }
    pausedUntil = 0;
    report(answer);
    // The same answer again: a body can be read only once.
    return new Response(text, { status, statusText, headers });
  }

  return {
    fetch: (input, init) => (isRenewal(input) ? renew(input, init) : send(input, init)),
    async whileSigningOut(work) {
      signOuts++;
      let ended = false;
      const end = () => {
        if (ended) return;
        ended = true;
        clearTimeout(timer);
        signOuts--;
      };
      const timer = setTimeout(end, SIGN_OUT_LIMIT_MS);
      for (const stop of [...stopForSignOut]) stop();
      try {
        return await work();
      } finally {
        end();
      }
    },
    setServerThere(there) {
      serverThere = there;
      if (!there) return;
      const waiting = whenThere;
      whenThere = [];
      for (const goOn of waiting) goOn();
    },
  };
}
