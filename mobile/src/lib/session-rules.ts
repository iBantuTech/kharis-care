// Who is signed in when the app opens, and what a failed renewal of the
// sign-in means (Task 14b).
//
// The rule: no signal is NOT the same as signed out. Only a clear refusal by
// the server, the carer's own sign-out, or the deactivation flow signs a
// carer out. Everything unknown means "try again later".
//
// Pure: no network, no storage, no logging. Never return a token from here:
// only the user's id, times and short codes leave this file.
// Tested in mobile/tests/session-rules.test.ts.

// --- The session stored on this phone -----------------------------------------

export type StoredSession =
  | { kind: 'none' }
  // Something is stored, but it cannot be read.
  | { kind: 'unreadable' }
  // expiresAt: when the access token runs out, in milliseconds.
  | { kind: 'found'; userId: string; expiresAt: number };

type Fields = Record<string, unknown>;

function asFields(value: unknown): Fields {
  return typeof value === 'object' && value !== null ? (value as Fields) : {};
}

const isText = (value: unknown): value is string => typeof value === 'string' && value !== '';

// raw: the text the Supabase client (auth-js) stored. Its format belongs to
// that library, so a test signs in with the real library and reads it back.
export function readStoredSession(raw: string | null): StoredSession {
  if (raw === null) return { kind: 'none' };
  let session: Fields;
  try {
    session = asFields(JSON.parse(raw));
  } catch {
    return { kind: 'unreadable' };
  }
  const userId = asFields(session.user).id;
  const expiresAt = session.expires_at;
  if (
    !isText(session.access_token) ||
    !isText(session.refresh_token) ||
    !isText(userId) ||
    typeof expiresAt !== 'number' ||
    !Number.isFinite(expiresAt)
  ) {
    return { kind: 'unreadable' };
  }
  return { kind: 'found', userId, expiresAt: expiresAt * 1000 };
}

// --- What the app does when it opens ------------------------------------------

export type StartDecision =
  // Nobody is signed in.
  | 'sign_in'
  // The saved sign-in cannot be read: sign-in screen, and clear nothing.
  | 'sign_in_unreadable'
  // Signed in, but the agency is not known on this phone yet: needs a
  // connection once. Clear nothing.
  | 'finish_online'
  // The phone holds another user's data: open nobody's, and clear nothing
  // until the server has confirmed the new user (identity.ts).
  | 'other_user'
  // The sign-in is still valid: a short membership check, then open.
  | 'check_then_open'
  // The sign-in must be renewed first: open now, renew when there is signal.
  | 'open_now';

// auth-js counts a token as expired this long before it really is.
export const EXPIRY_MARGIN_MS = 90_000;

// identityUserId: whose identity copy is on this phone. null: there is none.
export function decideStart(
  stored: StoredSession,
  identityUserId: string | null | 'unreadable',
  now: number,
): StartDecision {
  if (stored.kind === 'none') return 'sign_in';
  if (stored.kind === 'unreadable' || identityUserId === 'unreadable') return 'sign_in_unreadable';
  if (identityUserId === null) return 'finish_online';
  if (identityUserId !== stored.userId) return 'other_user';
  return stored.expiresAt - now < EXPIRY_MARGIN_MS ? 'open_now' : 'check_then_open';
}

// --- The server's answer to a renewal -----------------------------------------

// The only codes that mean "this sign-in has ended". Checked in Supabase's
// docs and auth server source, 2026-12-26: a renewal whose answer was lost is
// NOT refused, however late the retry, so refresh_token_already_used means
// that the server has really ended the session.
const REFUSAL_CODES: readonly string[] = [
  'refresh_token_not_found',
  'refresh_token_already_used',
  'session_not_found',
  'session_expired',
  'user_not_found',
  'user_banned',
];

export type RenewalAnswer =
  | { kind: 'renewed' }
  | { kind: 'refused'; code: string }
  // code: for the error report. null when there was none we can safely send.
  | { kind: 'later'; code: string | null };

// Short codes only, so that no server text can reach a report.
function safeCode(body: Fields): string | null {
  const code = isText(body.code) ? body.code : body.error_code;
  return isText(code) && /^[a-z_]{1,50}$/.test(code) ? code : null;
}

// body: the answer read as JSON, or undefined when it was not JSON (for
// example a Wi-Fi login page).
export function sortRenewalAnswer(status: number, body: unknown): RenewalAnswer {
  const fields = asFields(body);
  if (
    status >= 200 &&
    status < 300 &&
    isText(fields.access_token) &&
    isText(fields.refresh_token) &&
    typeof fields.expires_in === 'number' &&
    fields.expires_in > 0 &&
    isText(asFields(fields.user).id)
  ) {
    return { kind: 'renewed' };
  }
  const code = safeCode(fields);
  if (status >= 400 && status < 500 && code !== null && REFUSAL_CODES.includes(code)) {
    return { kind: 'refused', code };
  }
  return { kind: 'later', code };
}

// --- Is the server back? ------------------------------------------------------

// Only Supabase's own health answer counts: a Wi-Fi login page can also
// answer with status 200.
export function isSupabaseHealthy(status: number, body: unknown): boolean {
  const fields = asFields(body);
  return status === 200 && fields.name === 'GoTrue' && isText(fields.version);
}

const WAITS_MS: readonly number[] = [2_000, 4_000, 8_000];
const LONGEST_WAIT_MS = 15_000;

// How long to wait before asking again. checksDone: how many have failed.
export function nextCheckWait(checksDone: number): number {
  return WAITS_MS[checksDone] ?? LONGEST_WAIT_MS;
}

// The server is there, but this many renewals in a row did not work: tell the
// carer and offer "Sign in again".
const RENEWALS_BEFORE_TELLING = 2;

export function renewalIsStuck(failedInARow: number): boolean {
  return failedInARow >= RENEWALS_BEFORE_TELLING;
}
