// What happens when the carer taps Check in or Check out (Task 17), and when
// the phone looks where it is.
//
// The tap is saved at once and the screen goes on; the location is looked for
// afterwards, by itself, for at most 20 seconds. Nothing here waits for the
// network, and no missing location ever stops the carer.

import { getCachedIdentity, type Identity } from '@/lib/identity';
import { finishTap, installId, saveLastSeenNear, saveTap } from '@/lib/powersync/database';

import { LOCATION_CHECK_EVERY_MS } from './constants.ts';
import { eventExtras, extrasMetadata } from './location-reason.ts';
import { findLocation, type SearchResult } from './location.ts';
import { type EventKind, type Fix, isNear, type Point } from './visit-rules.ts';

// --- Check in and Check out ------------------------------------------------------

// Resolves as soon as the tap is safe on the phone. false: this visit already
// has one (a double tap), so nothing was saved. Throws only when the phone
// could not save it; the screen must then say so. Two kinds ("Check in now"
// at a check-out) are saved together, with one time and one location.
export async function recordTap(input: {
  identity: Identity;
  visitId: string;
  kinds: EventKind[];
  // Where the client lives, if known: for "last seen near".
  client: Point | null;
  // The carer was asked and wants to send another one. See saveTap().
  again?: boolean;
}): Promise<boolean> {
  // First of all: the moment of the tap.
  const tappedAt = Date.now();
  const { identity, visitId, kinds, client, again = false } = input;
  const ids = await saveTap({
    userId: identity.userId,
    agencyId: identity.agencyId,
    membershipId: identity.membershipId,
    visitId,
    kinds,
    tappedAt,
    again,
  });
  if (ids === null) return false;

  // Goes on by itself after this function has answered.
  void addLocation(ids, tappedAt).then((fix) => {
    if (kinds.includes('check_in')) return markIfNear(fix, client, visitId, identity.userId);
  });
  return true;
}

const FINISH_TRIES = 3;
const FINISH_RETRY_MS = 2_000;

async function addLocation(ids: string[], tappedAt: number): Promise<Fix | null> {
  const found = await findLocation(tappedAt);
  await finishWithRetries(ids, found.fix, await packExtras(found));
  return found.fix;
}

// The three extras of the event (Task 18c): the install id, why there is no
// location, and whether the location was faked. Never in the way: anything
// going wrong here sends them empty.
async function packExtras(found: SearchResult): Promise<string | null> {
  try {
    return extrasMetadata(await installId(), eventExtras(found.fix, found.ended));
  } catch {
    return null;
  }
}

// Tries again in this run, so a tap does not stay "Finding your location…"
// until the app is next started (CodeRabbit, 2026-12-20). If every try fails
// the tap is still safe: the next start finishes it without a location.
async function finishWithRetries(
  ids: string[],
  fix: Fix | null,
  extras: string | null,
): Promise<void> {
  for (let attempt = 1; attempt <= FINISH_TRIES; attempt++) {
    try {
      await finishTap(ids, fix, extras);
      return;
    } catch {
      if (attempt < FINISH_TRIES) {
        await new Promise((resolve) => setTimeout(resolve, FINISH_RETRY_MS));
      }
    }
  }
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
  // A look started before a sign-out can end after the next sign-in: write
  // only for the person signed in now (CodeRabbit, 2026-12-20). Read from the
  // identity saved on this phone, never from the network, so it also works
  // offline when the sign-in token has run out.
  const signedIn = await getCachedIdentity().catch(() => null);
  if (signedIn?.userId !== userId) return;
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
  return (await findLocation(now)).fix;
}
