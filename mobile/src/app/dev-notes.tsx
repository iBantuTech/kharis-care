// The old notes screen, for DEVELOPMENT BUILDS ONLY (Task 17): the sync tests
// still use it. It goes away together with the sync_probe table.
//
// Every file in app/ becomes a screen, in production too, so there this one
// only leads back to the visits. The notes screen itself is behind require()
// inside the __DEV__ check, which keeps it out of a production bundle.

import { Redirect } from 'expo-router';

const notes: typeof import('@/components/notes-screen') | null = __DEV__
  ? // eslint-disable-next-line @typescript-eslint/no-require-imports
    require('@/components/notes-screen')
  : null;

export default function DevNotes() {
  return notes ? <notes.default /> : <Redirect href="/" />;
}
