'use client';

// Stands in front of every page (Task 19b): first the sign-in, then the check
// who this is, and only then the page. app/layout.tsx puts it around
// everything, so it lives as long as the tab shows the app.
//
// The pages inside get the person and the calls with useSession().

import { createContext, type ReactNode, useContext, useEffect, useSyncExternalStore } from 'react';

import { type Adding, createAdding } from '@/lib/adding';
import { createManagerApi, type ManagerApi, type Me } from '@/lib/manager-api';
import { identify, reportFailedCall } from '@/lib/report';
import { createSession, type Session, type SessionState } from '@/lib/session';
import type { SignIn } from '@/lib/sign-in';
import { startWords } from '@/lib/start-words';
import { browserSignIn, onBlank } from '@/lib/supabase';
import { MESSAGES } from '@/lib/words';

import { AddingPanel } from './adding-panel';
import { IdleWatch } from './idle-watch';
import { SignInForm } from './sign-in-form';
import { Button, PageBody, Problem } from './ui';

type Parts = { signIn: SignIn<unknown>; api: ManagerApi; session: Session; adding: Adding };

let one: Parts | null = null;

// One for the tab, made when the page has opened in the browser.
function parts(): Parts {
  if (one) return one;
  const signIn = browserSignIn();
  const api = createManagerApi(signIn, reportFailedCall);
  const session = createSession(signIn, api, identify);
  onBlank(session.end);
  one = { signIn, api, session, adding: createAdding(api) };
  return one;
}

type InsideParts = { me: Me; api: ManagerApi; adding: Adding };

const Inside = createContext<InsideParts | null>(null);

export function useSession(): InsideParts {
  const inside = useContext(Inside);
  if (!inside) throw new Error('Only inside the session gate.');
  return inside;
}

const OPENING: SessionState = { kind: 'opening' };

export function SessionGate({ children }: { children: ReactNode }) {
  const state = useSyncExternalStore(
    (listener) => parts().session.listen(listener),
    () => parts().session.state(),
    // On the server: no sign-in, no data.
    () => OPENING,
  );
  useEffect(() => parts().session.open(), []);

  if (state.kind === 'gone') return null;
  if (state.kind === 'opening') return <Wait />;

  const { signIn, api, session, adding } = parts();
  if (state.kind === 'sign_in') {
    return (
      <SignInForm
        signIn={signIn}
        why={startWords(window.location.search)}
        onSignedIn={() => {
          forgetReason();
          session.check();
        }}
      />
    );
  }
  return (
    <>
      <IdleWatch signIn={signIn} />
      <header className="flex flex-wrap items-center gap-x-4 gap-y-2 border-b border-gray-300 px-6 py-3">
        <span className="font-semibold">Kharis Care</span>
        <span className="ml-auto">
          {state.kind === 'ready' &&
            `${state.me.name ?? MESSAGES.noName}, ${state.me.agencyName}`}
        </span>
        <Button look="quiet" onClick={() => void signIn.signOut()}>
          Sign out
        </Button>
      </header>
      {state.kind === 'checking' && <Wait />}
      {state.kind === 'problem' && (
        <PageBody>
          <div className="mb-4">
            <Problem>{state.words}</Problem>
          </div>
          <Button onClick={session.check}>Try again</Button>
        </PageBody>
      )}
      {state.kind === 'ready' && (
        <>
          <AddingPanel adding={adding} />
          <Inside.Provider value={{ me: state.me, api, adding }}>{children}</Inside.Provider>
        </>
      )}
    </>
  );
}

function Wait() {
  return (
    <PageBody>
      <p role="status">Opening...</p>
    </PageBody>
  );
}

// The reason for the last sign-out leaves the address with a new sign-in.
function forgetReason(): void {
  const address = new URL(window.location.href);
  if (!address.searchParams.has('left')) return;
  address.searchParams.delete('left');
  address.searchParams.delete('adding');
  window.history.replaceState(null, '', address.pathname + address.search);
}
