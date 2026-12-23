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

import * as SecureStore from 'expo-secure-store';

import { clearLocalData, onlyOnPhoneCount, sendWaitingRecords } from '@/lib/powersync/database';
import { supabase } from '@/lib/supabase';

const STORE_KEY = 'kharis.identity';

export type Identity = {
  userId: string;
  membershipId: string;
  agencyId: string;
};

export type IdentityProblem = 'unreachable' | 'not_active' | 'other_user_notes' | 'failed';

const MESSAGES: Record<IdentityProblem, string> = {
  unreachable:
    'You need an internet connection the first time you sign in on this phone. ' +
    'If you are online, the server may be waking up: please try again in a few minutes.',
  not_active: 'This account is not active in an agency. Please speak to your manager.',
  other_user_notes:
    'This phone holds records from another user that have not reached the server. ' +
    'That user must sign in on this phone first, or speak to their manager.',
  failed: 'Something went wrong while checking your account. Please try again.',
};

export class IdentityError extends Error {
  readonly problem: IdentityProblem;
  constructor(problem: IdentityProblem) {
    super(MESSAGES[problem]);
    this.name = 'IdentityError';
    this.problem = problem;
  }
}

function isIdentity(value: unknown): value is Identity {
  const v = value as Partial<Identity> | null;
  return (
    typeof v === 'object' &&
    v !== null &&
    typeof v.userId === 'string' &&
    typeof v.membershipId === 'string' &&
    typeof v.agencyId === 'string'
  );
}

export async function getCachedIdentity(): Promise<Identity | null> {
  const raw = await SecureStore.getItemAsync(STORE_KEY);
  if (raw === null) return null;
  try {
    const parsed: unknown = JSON.parse(raw);
    return isIdentity(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

export async function clearIdentity(): Promise<void> {
  await SecureStore.deleteItemAsync(STORE_KEY);
}

// Online lookup of the user's active membership. RLS lets every member
// read their own row. Saves nothing (saveIdentity does).
async function lookUpIdentity(userId: string): Promise<Identity> {
  const { data, error, status } = await supabase
    .from('memberships')
    .select('id, agency_id, status')
    .eq('user_id', userId);

  if (error) {
    // No response at all, or the server is down or waking up.
    if (status === 0 || status >= 500) throw new IdentityError('unreachable');
    throw new IdentityError('failed');
  }

  const active = (data ?? []).filter((row) => row.status === 'active');
  if (active.length !== 1) throw new IdentityError('not_active');

  return {
    userId,
    membershipId: active[0].id,
    agencyId: active[0].agency_id,
  };
}

async function saveIdentity(identity: Identity): Promise<Identity> {
  await SecureStore.setItemAsync(STORE_KEY, JSON.stringify(identity));
  return identity;
}

// Called after sign-in and at start-up with a saved session.
// Returns the identity, or throws an IdentityError with a plain message.
export async function resolveIdentity(userId: string): Promise<Identity> {
  const cached = await getCachedIdentity();

  if (cached && cached.userId !== userId) {
    // The phone still holds the previous user's data.
    if ((await onlyOnPhoneCount()) > 0) throw new IdentityError('other_user_notes');
    // Check the new user BEFORE anything is deleted: if they are refused, or
    // the server cannot be reached, nobody took over, and the previous
    // user's drafts and rejected copies stay (CodeRabbit, 2026-12-23).
    const next = await lookUpIdentity(userId);
    // Nothing would be lost: clear it all, the previous user's rejected
    // notes and drafts included (the server holds the rejected records), so
    // this user starts empty. clearLocalData still refuses if a record waits.
    await clearLocalData({ keepHeld: false });
    await clearIdentity();
    return saveIdentity(next);
  }

  const sameUserCopy = cached && cached.userId === userId ? cached : null;

  try {
    return await saveIdentity(await lookUpIdentity(userId));
  } catch (e) {
    // Offline or server unreachable: the saved copy for this same user is
    // good enough. Never for a first sign-in.
    if (e instanceof IdentityError && e.problem === 'unreachable' && sameUserCopy) {
      return sameUserCopy;
    }
    // Deactivated with records still waiting on this phone: send them before
    // the app signs them out, so the server can hold them for a decision.
    // Only this same user's records. If sending fails, they stay on the
    // phone and the next sign-in tries again.
    if (e instanceof IdentityError && e.problem === 'not_active' && sameUserCopy) {
      await sendWaitingRecords().catch(() => {});
    }
    throw e;
  }
}
