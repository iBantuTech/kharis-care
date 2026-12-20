// What happens when the carer taps Check in or Check out (Task 17), and when
// the phone looks where it is.
//
// The tap is saved at once and the screen goes on; the location is looked for
// afterwards, by itself, for at most 20 seconds. Nothing here waits for the
// network, and no missing location ever stops the carer.

import type { Identity } from '@/lib/identity';
import { finishTap, saveLastSeenNear, saveTap } from '@/lib/powersync/database';

import { LOCATION_CHECK_EVERY_MS } from './constants.ts';
import { findLocation } from './location.ts';
import { type EventKind, type Fix, isNear, type Point } from './visit-rules.ts';

// --- Check in and Check out ------------------------------------------------------

// Resolves as soon as the tap is safe on the phone. false: this visit already
// has one (a double tap), so nothing was saved. Throws only when the phone
// could not save it; the screen must then say so.
export async function recordTap(input: {
  identity: Identity;
  visitId: string;
  kind: EventKind;
  // Where the client lives, if known: for "last seen near".
  client: Point | null;
  // The carer was asked and wants to send another one. See saveTap().
  again?: boolean;
}): Promise<boolean> {
  // First of all: the moment of the tap.
  const tappedAt = Date.now();
  const { identity, visitId, kind, client, again = false } = input;
  const id = await saveTap({
    userId: identity.userId,
    agencyId: identity.agencyId,
    membershipId: identity.membershipId,
    visitId,
    kind,
    tappedAt,
    again,
  });
  if (id === null) return false;

  // Goes on by itself after this function has answered.
  void addLocation(id, tappedAt).then((fix) => {
    if (kind === 'check_in') return markIfNear(fix, client, visitId, identity.userId);
  });
  return true;
}

async function addLocation(id: string, tappedAt: number): Promise<Fix | null> {
  const fix = await findLocation(tappedAt);
  // If this fails, the tap is still safe: the next start of the app finishes
  // it without a location.
  await finishTap(id, fix).catch(() => {});
  return fix;
}

// --- Last seen near the client ----------------------------------------------------

// Remembers the time (never the place) when the phone was near the client.
export async function markIfNear(
  fix: Fix | null,
  client: Point | null,
  visitId: string,
  userId: string,
): Promise<void> {
  if (!fix || !client || !isNear(fix, client)) return;
  await saveLastSeenNear({ visitId, userId, seenAt: fix.takenAt }).catch(() => {
    // Only a help for later. Never in the way.
  });
}

// One look at where the phone is, at most every 5 minutes for each purpose,
// to save battery. null: too soon, or no location.
const lastLook: Record<'visit_open' | 'check_out_prompt', number | null> = {
  visit_open: null,
  check_out_prompt: null,
};

export async function lookWhereWeAre(purpose: keyof typeof lastLook): Promise<Fix | null> {
  const now = Date.now();
  const last = lastLook[purpose];
  // A negative difference: the phone's clock was set back. Look again.
  if (last !== null && now >= last && now - last < LOCATION_CHECK_EVERY_MS) return null;
  lastLook[purpose] = now;
  return findLocation(now);
}
