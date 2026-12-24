// The phone's install id (Task 18c): a random id made ONCE on this phone and
// kept, sent as p_device_id with every check-in and check-out, so a manager can
// later see "check-in and check-out from different phones" (Phase 2).
//
// It is NOT a hardware id or an advertising id, and nothing is read from the
// phone to make it: it is a random uuid. It says nothing about the person.
//
// Where it lives: secure storage, beside the identity copy. Sign-out does not
// clear it. A reinstall on Android makes a new one. On an iPhone secure
// storage can survive an uninstall, so a reinstall may keep the same id
// (recorded for the iPhone test; see mobile/docs/tasks-and-notes.md).
//
// Never in the way of care: getInstallId() never throws. If storage fails it
// returns null and the check-in is sent without it. It never waits more than
// 3 seconds: storage that hangs also gives null. Never logged.

import * as SecureStore from 'expo-secure-store';

const STORE_KEY = 'kharis.install_id';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// Kept after the first read, so later check-ins do not wait on storage.
let known: string | null = null;
// One read or creation at a time, so two check-ins at once never make two ids.
let inProgress: Promise<string | null> | null = null;

// newId: makes a fresh uuid (the caller passes the database's uuid(); this
// file does not import the database, which itself uses this file).
export function getInstallId(newId: () => Promise<string>): Promise<string | null> {
  if (known) return Promise.resolve(known);
  if (!inProgress) {
    inProgress = readOrCreate(newId).finally(() => {
      inProgress = null;
    });
  }
  return withDeadline(inProgress, INSTALL_ID_WAIT_MS);
}

// The longest a check-in waits for the id. Storage that hangs must never keep
// a check-in from uploading, or sync from starting (CodeRabbit, 2026-12-24).
const INSTALL_ID_WAIT_MS = 3000;

// The lookup's answer, or null once the time is up. The lookup itself keeps
// running: if it finishes later, the id is remembered for the next check-in.
function withDeadline(lookup: Promise<string | null>, ms: number): Promise<string | null> {
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(null), ms);
    lookup.then(
      (id) => {
        clearTimeout(timer);
        resolve(id);
      },
      () => {
        clearTimeout(timer);
        resolve(null);
      },
    );
  });
}

async function readOrCreate(newId: () => Promise<string>): Promise<string | null> {
  try {
    const saved = await SecureStore.getItemAsync(STORE_KEY);
    if (saved && UUID.test(saved)) {
      known = saved;
      return saved;
    }
    const made = await newId();
    if (!UUID.test(made)) return null;
    await SecureStore.setItemAsync(STORE_KEY, made);
    known = made;
    return made;
  } catch {
    return null;
  }
}
