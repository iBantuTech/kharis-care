// Who the signed-in user is inside their agency (Task 9, decision B).
//
// memberships is never synced to the phone, but every note needs the
// writer's membership_id and agency_id. So the app reads them ONLINE at
// sign-in and keeps a copy in secure storage (ids only, no name or email).
// The first sign-in on a phone must be online. The real app needs an
// offline-safe identity design (open item).
//
// The copy also records whose notes are on the phone. While that user has
// records that exist only on this phone (waiting to upload, or rejected and
// not sent), nobody else may sign in on it (the user's decision,
// 2026-12-12). The copy is deleted only after the local data was cleared,
// and it stays while rejected notes are kept for that user (Task 13b).
// A different user is checked online first; the phone is cleared for them
// only once they are known to be an active member (Task 18c review).
//
// Only a clear "not active" from our server may sign a carer out. No signal,
// a Wi-Fi login page or a server error never does (Task 14b). What an answer
// means is decided in identity-rules.ts.
//
// Nothing here logs anything.

import * as SecureStore from 'expo-secure-store';

import { mayAskForSession } from '@/lib/connection';
import {
  afterLookup,
  type Identity,
  type MembershipAnswer,
  readIdentityCopy,
  type SavedIdentity,
  sortMembershipReply,
} from '@/lib/identity-rules';
import {
  clearLocalData,
  onlyOnPhoneCount,
  RecordsWaitingError,
  sendWaitingRecords,
  stopSync,
  whoseRecords,
} from '@/lib/powersync/database';
import { supabase } from '@/lib/supabase';

export type { Identity };

const STORE_KEY = 'kharis.identity';

// The longest a read or a write of the copy may take.
const STORE_LIMIT_MS = 5_000;
// The longest the lookup may take. Short when the app can open without it.
const LOOKUP_WITH_COPY_MS = 5_000;
const LOOKUP_WITHOUT_COPY_MS = 15_000;

// not_active and other_user_notes: this person cannot use this phone now.
// not_checked and storage: try again. Never sign out or clear for these two.
export type IdentityProblem = 'not_active' | 'other_user_notes' | 'not_checked' | 'storage';

const MESSAGES: Record<IdentityProblem, string> = {
  not_active: 'This account is not active in an agency. Please speak to your manager.',
  other_user_notes:
    'This phone holds records from another user that have not reached the server. ' +
    'That user must sign in on this phone first, or speak to their manager.',
  not_checked:
    'Connect to the internet to finish signing in. ' +
    'If you are online, please try again in a few minutes.',
  storage: 'This phone could not save your sign-in. Please close the app and open it again.',
};

export class IdentityError extends Error {
  readonly problem: IdentityProblem;
  constructor(problem: IdentityProblem) {
    super(MESSAGES[problem]);
    this.name = 'IdentityError';
    this.problem = problem;
  }
}

// The work's result, or `late` when it takes too long or fails. A result that
// comes later is ignored.
async function within<T>(work: Promise<T>, limitMs: number, late: T): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const limit = new Promise<T>((resolve) => {
    timer = setTimeout(() => resolve(late), limitMs);
  });
  try {
    return await Promise.race([work, limit]);
  } catch {
    return late;
  } finally {
    clearTimeout(timer);
  }
}

// --- The copy on this phone ---------------------------------------------------

// Never throws. A read that fails or hangs is 'unreadable', not 'none'.
export function readSavedIdentity(): Promise<SavedIdentity> {
  return within(SecureStore.getItemAsync(STORE_KEY).then(readIdentityCopy), STORE_LIMIT_MS, {
    kind: 'unreadable',
  });
}

// For the screens: who is signed in, or null when that cannot be read.
export async function getCachedIdentity(): Promise<Identity | null> {
  const saved = await readSavedIdentity();
  return saved.kind === 'found' ? saved.identity : null;
}

export async function clearIdentity(): Promise<void> {
  await SecureStore.deleteItemAsync(STORE_KEY);
}

async function saveIdentity(identity: Identity): Promise<void> {
  const saving = SecureStore.setItemAsync(STORE_KEY, JSON.stringify(identity)).then(() => true);
  if (!(await within(saving, STORE_LIMIT_MS, false))) throw new IdentityError('storage');
}

// --- The question to the server -------------------------------------------------

// Is this user an active member? RLS lets every member read their own row.
// Never throws, and changes nothing: a late answer is simply not heard.
async function lookUp(userId: string, limitMs: number): Promise<MembershipAnswer> {
  const notChecked: MembershipAnswer = { kind: 'not_checked' };
  const stop = new AbortController();
  try {
    return await within(askServer(userId, stop.signal), limitMs, notChecked);
  } finally {
    stop.abort();
  }
}

async function askServer(userId: string, signal: AbortSignal): Promise<MembershipAnswer> {
  if (!(await mayAskForSession())) return { kind: 'not_checked' };
  const { data } = await supabase.auth.getSession();
  if (signal.aborted || data.session?.user.id !== userId) return { kind: 'not_checked' };
  const reply = await supabase
    .from('memberships')
    .select('id, agency_id, user_id, status', { count: 'exact' })
    .eq('user_id', userId)
    // Without a session the library would send the public key instead, and the
    // answer would say nothing about this user. So their token is named here.
    .setHeader('Authorization', `Bearer ${data.session.access_token}`)
    .abortSignal(signal);
  return sortMembershipReply(userId, reply);
}

// --- For _layout.tsx ------------------------------------------------------------

// Called after sign-in and at start-up with a saved session, before
// startSync(). Returns the identity, or throws an IdentityError with a plain
// message.
export async function resolveIdentity(userId: string): Promise<Identity> {
  const saved = await readSavedIdentity();
  const own = saved.kind === 'found' && saved.identity.userId === userId ? saved.identity : null;

  // The phone still holds the previous user's data.
  if (saved.kind === 'found' && !own && (await onlyOnPhoneCount()) > 0) {
    throw new IdentityError('other_user_notes');
  }

  // The server is asked BEFORE anything is deleted: if this user is refused, or
  // the server cannot be reached, nobody took over, and the previous user's
  // drafts and rejected copies stay (CodeRabbit, 2026-12-23).
  const answer = await lookUp(userId, own ? LOOKUP_WITH_COPY_MS : LOOKUP_WITHOUT_COPY_MS);
  const after = afterLookup(answer, own);

  if (after.next === 'finish_online') throw new IdentityError('not_checked');
  if (after.next === 'sign_out') {
    // Only this same user's records.
    if (own) await sendBeforeSignOut();
    throw new IdentityError('not_active');
  }

  const { identity } = after;
  if (!own) await makeRoomFor(identity, saved);
  const unchanged =
    own?.membershipId === identity.membershipId && own.agencyId === identity.agencyId;
  if (!unchanged) await saveIdentity(identity);
  return identity;
}

// The server has confirmed this user, and the phone holds, or may hold,
// someone else's data. That is so without a copy too: Android's secure storage
// deletes a value it cannot decrypt any more and then says "nothing saved".
async function makeRoomFor(next: Identity, saved: SavedIdentity): Promise<void> {
  // No copy, or a damaged one: the records themselves say whose they are. When
  // they are this user's own, everything stays.
  if (saved.kind !== 'found' && (await whoseRecords(next)) === 'theirs') return;
  try {
    // Nothing would be lost: clear it all, the previous user's rejected
    // notes and drafts included (the server holds the rejected records), so
    // this user starts empty. It refuses if a record exists only here.
    await clearLocalData({ keepHeld: false });
  } catch (e) {
    if (e instanceof RecordsWaitingError) throw new IdentityError('other_user_notes');
    throw e;
  }
  await clearIdentity();
}

// The same question again, once the server can be reached: the app may have
// opened with the copy. 'stay' unless the server clearly says "not active".
// Saves, clears and signs out nothing.
export async function checkMembership(userId: string): Promise<'stay' | 'not_active'> {
  const saved = await readSavedIdentity();
  if (saved.kind !== 'found' || saved.identity.userId !== userId) return 'stay';
  const answer = await lookUp(userId, LOOKUP_WITHOUT_COPY_MS);
  return answer.kind === 'not_active' ? 'not_active' : 'stay';
}

// Before the app signs a deactivated user out: send what still waits on this
// phone, so the server can hold it for a decision. Stops sync first and waits
// for that. If anything fails, the records stay on the phone, and the next
// sign-in tries again. Never throws.
export async function sendBeforeSignOut(): Promise<void> {
  try {
    await stopSync();
    await sendWaitingRecords();
  } catch {
    // They stay in the queue.
  }
}
