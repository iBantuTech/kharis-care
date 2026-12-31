// One view on the screen = one call = one line in the log (Task 19b).
//
// A screen opens a view when it appears and closes it when it goes away. The
// call starts one tick later: React's development mode opens, closes and opens
// again at once, and then only the second one sends. A page that is left at
// once sends nothing, so it leaves no line in the log.
//
// Only the newest view may show its answer. The answer for a closed or
// overtaken view is thrown away when it arrives. A sign-out takes the whole
// page away (components/session-gate.tsx), and that closes its view.
// (The server may have logged it already: a line too many is allowed, a view
// without a line is not.)
//
// Only for reading. Adding a visit does not go through here: leaving the page
// must never stop it halfway.
//
// No network and no screen of its own. Tested in web/tests/view-loader.test.ts.

export type ViewLoader = {
  // Returns "close". `failed` is called when `send` itself breaks, so a page
  // never stays on "Loading" for ever.
  open<T>(
    send: (signal: AbortSignal) => Promise<T>,
    show: (answer: T) => void,
    failed: () => void,
  ): () => void;
};

export function createViewLoader(): ViewLoader {
  let closeNewest = () => {};

  return {
    open(send, show, failed) {
      closeNewest();

      let open = true;
      const stop = new AbortController();
      const timer = setTimeout(async () => {
        try {
          const answer = await send(stop.signal);
          if (open) show(answer);
        } catch {
          // The error itself goes nowhere: it could quote the answer.
          if (open) failed();
        }
      }, 0);

      const close = () => {
        open = false;
        clearTimeout(timer);
        stop.abort();
      };
      closeNewest = close;
      return close;
    },
  };
}
