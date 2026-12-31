// The 30 minutes without activity (Task 19b): when to warn, when to sign out.
//
// Times are compared, never counted: a sleeping laptop or a tab in the
// background does not tick. Two clocks are used:
//   wall    Date.now(): goes on during sleep, but somebody can change it;
//   steady  performance.now(): nobody can change it, but it may stand still
//           during sleep, and it starts again with every page load.
// The longer of the two times counts. When the wall clock moved more than a
// minute less than the steady one, somebody set it back: the sign-in ends.
//
// Several tabs share one 30 minutes. A tab knows both clocks of its own last
// activity; from another tab it can only read the wall clock's time. The later
// activity counts. For another tab's time the steady clock is taken as if it
// had run since then. Whether the wall clock was set back is still seen by the
// tab's own two clocks, and is looked at first. If the only tab that could see
// it was closed, the 30 minutes last longer by that much (a known limit too).
//
// What two clocks cannot see: the steady clock stood still during sleep AND
// the wall clock was set back by almost as long as the sleep. That looks like
// a short sleep (a known limit, web/docs/manager-screens.md).
//
// Pure: no timer and no clock of its own. Tested in web/tests/idle.test.ts.

export const IDLE_LIMIT_MS = 30 * 60_000;
export const IDLE_WARNING_MS = 29 * 60_000;

// A laptop's clock is corrected by itself now and then, by a little.
const SMALL_CORRECTION_MS = 60_000;

export type Clocks = { wall: number; steady: number };

export type IdleState = 'active' | 'warn' | 'over';

export function idleState(last: Clocks, now: Clocks): IdleState {
  const wall = now.wall - last.wall;
  const steady = now.steady - last.steady;
  // Not numbers: we do not know, so it is over.
  if (!Number.isFinite(wall) || !Number.isFinite(steady)) return 'over';
  if (steady - wall > SMALL_CORRECTION_MS) return 'over';
  const idle = Math.max(wall, steady);
  if (idle >= IDLE_LIMIT_MS) return 'over';
  return idle >= IDLE_WARNING_MS ? 'warn' : 'active';
}

// A key, click, touch or scroll. The limit is looked at FIRST: the click that
// wakes a laptop after an hour must not rescue the sign-in. Gives the new
// "last activity", or null when it was already over.
export function afterActivity(last: Clocks, now: Clocks): Clocks | null {
  return idleState(last, now) === 'over' ? null : now;
}

// The last activity is kept beside the sign-in, so that a browser refresh does
// not start the 30 minutes again and the other tabs can read it. Only the wall
// clock can be kept.
export function savedForm(last: Clocks): string {
  return String(Math.round(last.wall));
}

// At a page load, BEFORE the Supabase client is made. null: do not use the
// stored sign-in (too old, no time beside it, or a time in the future).
export function restored(saved: string | null, now: Clocks): Clocks | null {
  if (saved === null || !/^\d{1,15}$/.test(saved)) return null;
  const wall = Number(saved);
  const ago = now.wall - wall;
  if (ago < -SMALL_CORRECTION_MS) return null;
  // As if this page had been open since then. It may be a time before zero.
  const last = { wall, steady: now.steady - Math.max(ago, 0) };
  return idleState(last, now) === 'over' ? null : last;
}

// The last activity of all tabs together, before a tab ends anything or writes
// a new time. own: this tab's. saved: the shared one. null: it is over, because
// the shared time is too old, missing, damaged or in the future, or because the
// wall clock was set back since this tab last looked.
export function newest(own: Clocks, saved: string | null, now: Clocks): Clocks | null {
  const setBack = now.steady - own.steady - (now.wall - own.wall);
  if (!(setBack <= SMALL_CORRECTION_MS)) return null;
  const shared = restored(saved, now);
  if (shared === null) return null;
  return shared.wall > own.wall ? shared : own;
}
