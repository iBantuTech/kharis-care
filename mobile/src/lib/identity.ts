// Who the signed-in user is inside their agency (Task 9, decision B).
//
// memberships is never synced to the phone, but every note needs the
// writer's membership_id and agency_id. So the app reads them ONLINE at
// sign-in and keeps a copy in secure storage (ids only, no name or email).
// The first sign-in on a phone must be online. The real app needs an
// offline-safe identity design (open item).
//
// The copy also records whose notes are on the phone. While that user has
// notes waiting to upload, nobody else may sign in on this phone (the
// user's decision, 2026-12-12). The copy is deleted only after the local
// data was cleared.

import * as SecureStore from 'expo-secure-store';

import { clearLocalData, waitingUploadCount } from '@/lib/powersync/database';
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
    'This phone holds notes from another user that have not uploaded yet. ' +
    'That user must sign in first so the notes can upload.',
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
// read their own row.
async function fetchIdentity(userId: string): Promise<Identity> {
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

  const identity: Identity = {
    userId,
    membershipId: active[0].id,
    agencyId: active[0].agency_id,
  };
  await SecureStore.setItemAsync(STORE_KEY, JSON.stringify(identity));
  return identity;
}

// Called after sign-in and at start-up with a saved session.
// Returns the identity, or throws an IdentityError with a plain message.
export async function resolveIdentity(userId: string): Promise<Identity> {
  const cached = await getCachedIdentity();

  if (cached && cached.userId !== userId) {
    // The phone still holds the previous user's data.
    if ((await waitingUploadCount()) > 0) throw new IdentityError('other_user_notes');
    // Nothing waiting: clear it so this user starts empty.
    await clearLocalData();
    await clearIdentity();
  }

  const sameUserCopy = cached && cached.userId === userId ? cached : null;

  try {
    return await fetchIdentity(userId);
  } catch (e) {
    // Offline or server unreachable: the saved copy for this same user is
    // good enough. Never for a first sign-in.
    if (e instanceof IdentityError && e.problem === 'unreachable' && sameUserCopy) {
      return sameUserCopy;
    }
    throw e;
  }
}
