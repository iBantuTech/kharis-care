// Who is signed in, and which screen the app shows (Task 14b).
//
// Everything that can open the app or sign someone out goes through here, one
// step at a time, in order: the app opening, a sign-in, a sign-out, "we are
// back" and "the server ended this sign-in".
//
// The rules:
// - No signal is not signed out. Only the carer, a clear refusal by the server
//   or a clear "not active" ends a sign-in.
// - Records that exist only on this phone are never cleared. When the app
//   signs someone out, their rejected records and drafts stay too.
// - Someone who is refused never touches the previous carer's data.
//
// Everything it needs is passed in (app-session.ts), so npm test can run it.
// Never log here. Tested in mobile/tests/sign-in-flow.test.ts.

import type { Identity, MembershipAnswer, SavedIdentity } from './identity-rules.ts';
import { decideStart, EXPIRY_MARGIN_MS, type StoredSession } from './session-rules.ts';

export type SessionView =
  // The splash screen is still up.
  | { screen: 'starting' }
  | { screen: 'sign_in'; notice: string | null }
  | { screen: 'loading'; text: string }
  | { screen: 'open' }
  // Signed in, but the app cannot open yet: "Try again" and "Sign out".
  | { screen: 'not_ready'; message: string; busy: boolean };

export const GENERIC_PROBLEM = 'Something went wrong while signing in. Please try again.';
export const SIGN_IN_ENDED =
  'Your sign-in has ended. Please sign in again. Anything not yet sent is still on this phone.';
export const SIGN_OUT_FAILED = 'Sign-out did not work. Please try again.';
const GETTING_READY = 'Getting things ready…';
const SIGNING_OUT = 'Signing out…';

// The loading screen stays up at least this long, so it never flickers.
const MIN_LOADING_MS = 500;
// A stored sign-in that cannot be read is read again: it can be a short fault.
const READS = 3;
const READ_AGAIN_MS = 500;
// No clear answer to "still active?": asked again after this long.
const CHECK_AGAIN_MS = 30_000;

export type FlowParts = {
  readStoredSignIn: () => Promise<StoredSession>;
  readSavedIdentity: () => Promise<SavedIdentity>;
  // Throws an IdentityError (identity.ts).
  resolveIdentity: (userId: string) => Promise<Identity>;
  checkMembership: (userId: string) => Promise<MembershipAnswer['kind']>;
  // The words for "not active".
  notActiveMessage: string;
  sendBeforeSignOut: () => Promise<void>;
  clearIdentity: () => Promise<void>;
  startSync: () => Promise<void>;
  stopSync: () => Promise<void>;
  clearLocalData: (options: { keepHeld: boolean }) => Promise<boolean>;
  wasSignOutChosen: () => boolean;
  startConnection: () => void;
  stopConnection: () => void;
  signOutOnThisPhone: () => Promise<boolean>;
  // A "Sign in again" under way may store nothing any more.
  giveUpSignIn: () => void;
  // For error reports: ids only. null: nobody.
  setReportIdentity: (identity: Identity | null) => void;
};

export type SignInFlow = {
  // Once, when the app starts.
  open: () => void;
  // Supabase's SIGNED_IN.
  signedIn: (userId: string) => void;
  // Supabase's SIGNED_OUT, or signOutOnThisPhone() said true.
  signedOut: () => void;
  // The keeper: Supabase answers again.
  back: () => void;
  // The keeper: the server has ended this sign-in.
  refused: () => void;
  // The two buttons of the "not ready" screen.
  tryAgain: () => void;
  leave: () => void;
  view: () => SessionView;
  // Calls the listener on every change. Returns the "stop" function.
  watch: (listener: () => void) => () => void;
};

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

export function createSignInFlow(parts: FlowParts): SignInFlow {
  let view: SessionView = { screen: 'starting' };
  const listeners = new Set<() => void>();

  // The user whose identity is known and whose sync runs.
  let activeUser: string | null = null;
  // Signed in, but not ready yet.
  let waitingUser: string | null = null;

  function show(next: SessionView): void {
    view = next;
    for (const listener of [...listeners]) listener();
  }

  // --- One step at a time --------------------------------------------------------

  let queue: Promise<void> = Promise.resolve();
  // Ends the quiet membership check, so that a sign-out never waits for it.
  let endCheck: (() => void) | null = null;
  // The one repeat of that check. Never more than one, and never for someone
  // who has signed out.
  let checkAgain: ReturnType<typeof setTimeout> | undefined;

  function add(step: () => Promise<void>): void {
    queue = queue.then(step).catch(() => {
      // Must never happen. Never stay on the splash or the loading screen, or
      // with buttons that are off.
      const busy = view.screen === 'not_ready' && view.busy;
      if (view.screen !== 'starting' && view.screen !== 'loading' && !busy) return;
      if (activeUser) show({ screen: 'open' });
      else if (waitingUser) show({ screen: 'not_ready', message: GENERIC_PROBLEM, busy: false });
      else show({ screen: 'sign_in', notice: GENERIC_PROBLEM });
    });
  }

  function addNow(step: () => Promise<void>): void {
    endCheck?.();
    add(step);
  }

  // Runs the work and shows the screen it returns. Meanwhile: the splash screen
  // at the start, the same screen with its buttons off when not ready, else the
  // loading screen.
  async function showAfter(text: string, work: () => Promise<SessionView>): Promise<void> {
    if (view.screen === 'starting') return show(await work());
    if (view.screen === 'not_ready') show({ ...view, busy: true });
    else show({ screen: 'loading', text });
    const next = work();
    await Promise.allSettled([next, sleep(MIN_LOADING_MS)]);
    show(await next);
  }

  // --- Opening ---------------------------------------------------------------------

  async function openWith(identity: Identity): Promise<SessionView> {
    parts.setReportIdentity(identity);
    await parts.startSync();
    activeUser = identity.userId;
    waitingUser = null;
    return { screen: 'open' };
  }

  async function setUp(userId: string): Promise<SessionView> {
    waitingUser = userId;
    // First: until the keeper runs, a renewal waits, and so does every question
    // that needs the session.
    parts.startConnection();
    try {
      return await openWith(await parts.resolveIdentity(userId));
    } catch (e) {
      const { problem, message } = e as { problem?: unknown; message?: unknown };
      const words = problem !== undefined && typeof message === 'string' ? message : GENERIC_PROBLEM;
      if (problem === 'not_active' || problem === 'other_user_notes') {
        return endSignIn(userId, { keepHeld: true, notice: words });
      }
      // Not checked, not saved, or a fault: nobody is signed out for that.
      parts.setReportIdentity(null);
      return { screen: 'not_ready', message: words, busy: false };
    }
  }

  async function readStoredAgain(): Promise<StoredSession> {
    let stored = await parts.readStoredSignIn();
    for (let i = 1; i < READS && stored.kind === 'unreadable'; i++) {
      await sleep(READ_AGAIN_MS);
      stored = await parts.readStoredSignIn();
    }
    return stored;
  }

  async function firstView(): Promise<SessionView> {
    const [stored, saved] = await Promise.all([readStoredAgain(), parts.readSavedIdentity()]);
    const savedUser = saved.kind === 'found' ? saved.identity.userId : null;
    const start = decideStart(
      stored,
      saved.kind === 'unreadable' ? 'unreadable' : savedUser,
      Date.now(),
    );
    if (stored.kind !== 'found') {
      // Nobody is signed in: finish a sign-out that was cut off. When it cannot
      // be read, clear nothing.
      if (start === 'sign_in') await clearPhone(true);
      return { screen: 'sign_in', notice: null };
    }
    if (start === 'open_now' && saved.kind === 'found') {
      waitingUser = stored.userId;
      parts.startConnection();
      return openWith(saved.identity);
    }
    return setUp(stored.userId);
  }

  // --- Ending ------------------------------------------------------------------------

  // Clears what may go. It refuses by itself while a record would be lost: then
  // everything stays, and only the same user can sign in.
  async function clearPhone(keepHeld: boolean): Promise<void> {
    try {
      const kept = await parts.clearLocalData({ keepHeld });
      // While rejected records or drafts stay, so does the record of whose they
      // are.
      if (!kept) await parts.clearIdentity();
    } catch {
      // Keep everything that is left.
    }
  }

  // already: the session is gone.
  async function endSignIn(
    userId: string,
    options: { keepHeld: boolean; notice: string | null; already?: boolean },
  ): Promise<SessionView> {
    clearTimeout(checkAgain);
    parts.stopConnection();
    parts.setReportIdentity(null);
    await parts.stopSync().catch(() => {});
    const gone = options.already || (await parts.signOutOnThisPhone().catch(() => false));
    const saved = await parts.readSavedIdentity();
    activeUser = null;
    waitingUser = null;
    // Only their own data. Someone who was refused leaves the phone as it was.
    if (gone && saved.kind === 'found' && saved.identity.userId === userId) {
      await clearPhone(options.keepHeld);
    }
    return { screen: 'sign_in', notice: options.notice };
  }

  // --- What the app is told -------------------------------------------------------------

  // Did the carer who is using the app tap "Sign out"? The mark stays from an
  // earlier sign-out until sync starts again, so without an active user it says
  // nothing.
  const signOutChosen = () => activeUser !== null && parts.wasSignOutChosen();

  async function handleSignedIn(userId: string): Promise<void> {
    const stored = await parts.readStoredSignIn();
    // An old message: they have signed out since.
    if (stored.kind === 'none' || (stored.kind === 'found' && stored.userId !== userId)) return;
    if (activeUser === userId) {
      // Supabase says it again, or "Sign in again" worked.
      parts.startConnection();
      if (view.screen !== 'open') show({ screen: 'open' });
      return;
    }
    if (activeUser !== null) {
      // Cannot happen: the sign-in screen only shows when nobody is signed in.
      clearTimeout(checkAgain);
      activeUser = null;
      await parts.stopSync();
    }
    await showAfter(GETTING_READY, () => setUp(userId));
  }

  async function handleSignedOut(): Promise<void> {
    const userId = activeUser ?? waitingUser;
    if (userId === null) return; // Done already.
    // The message alone never clears anything: the session must be gone.
    if ((await parts.readStoredSignIn()).kind !== 'none') return;
    const chosen = signOutChosen();
    await showAfter(SIGNING_OUT, () =>
      endSignIn(userId, {
        keepHeld: !chosen,
        notice: chosen ? null : SIGN_IN_ENDED,
        already: true,
      }),
    );
  }

  async function handleRefused(): Promise<void> {
    const userId = activeUser ?? waitingUser;
    // Their own sign-out is under way: it goes on by itself.
    if (userId === null || signOutChosen()) return;
    // First: a new session stored after this read would be removed as if it
    // were the refused one.
    parts.giveUpSignIn();
    const stored = await parts.readStoredSignIn();
    if (stored.kind === 'found' && stored.expiresAt - Date.now() >= EXPIRY_MARGIN_MS) {
      // "Sign in again" has stored a new session meanwhile.
      parts.startConnection();
      return;
    }
    await showAfter(SIGNING_OUT, () =>
      endSignIn(userId, { keepHeld: true, notice: SIGN_IN_ENDED }),
    );
  }

  async function handleBack(): Promise<void> {
    clearTimeout(checkAgain);
    if (waitingUser !== null) return handleTryAgain();
    const userId = activeUser;
    if (userId === null || signOutChosen()) return;
    // Quietly: the screen stays as it is.
    const verdict = await Promise.race([
      parts.checkMembership(userId),
      new Promise<'not_checked'>((resolve) => (endCheck = () => resolve('not_checked'))),
    ]).finally(() => (endCheck = null));
    if (verdict === 'not_checked') {
      // Sync can be connected by now, and then the keeper says nothing more.
      checkAgain = setTimeout(() => {
        if (activeUser === userId) back();
      }, CHECK_AGAIN_MS);
    }
    if (verdict !== 'not_active' || signOutChosen()) return;
    await showAfter(SIGNING_OUT, async () => {
      // The keeper still runs: sending needs the session.
      await parts.sendBeforeSignOut();
      return endSignIn(userId, { keepHeld: true, notice: parts.notActiveMessage });
    });
  }

  async function handleTryAgain(): Promise<void> {
    const userId = waitingUser;
    if (userId !== null) await showAfter(GETTING_READY, () => setUp(userId));
  }

  // "Sign out" while not ready. Clears nothing: whose data is on the phone is
  // not known, or it is the previous carer's.
  async function handleLeave(): Promise<void> {
    if (waitingUser === null) return;
    await showAfter(SIGNING_OUT, async () => {
      parts.stopConnection();
      if (!(await parts.signOutOnThisPhone().catch(() => false))) {
        parts.startConnection();
        return { screen: 'not_ready', message: SIGN_OUT_FAILED, busy: false };
      }
      waitingUser = null;
      return { screen: 'sign_in', notice: null };
    });
  }

  let opened = false;
  let backWaits = false;

  function back(): void {
    // One is enough, however many short drops there were.
    if (backWaits) return;
    backWaits = true;
    add(async () => {
      backWaits = false;
      await handleBack();
    });
  }

  return {
    open: () => {
      if (opened) return;
      opened = true;
      add(async () => showAfter(GETTING_READY, firstView));
    },
    signedIn: (userId) => addNow(() => handleSignedIn(userId)),
    signedOut: () => addNow(handleSignedOut),
    back,
    refused: () => addNow(handleRefused),
    tryAgain: () => addNow(handleTryAgain),
    leave: () => addNow(handleLeave),
    view: () => view,
    watch: (listener) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
  };
}
