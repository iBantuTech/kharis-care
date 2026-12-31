import type { NextConfig } from "next";
import { PHASE_DEVELOPMENT_SERVER } from "next/constants";

// Next.js calls this with the mode it runs in. Only the development server
// also treats files ending in .dev.tsx and .dev.ts as pages and routes, so
// dev-only test pages (for example app/dev/sentry-test) never exist in a
// production build (Task 12).
export default function config(phase: string): NextConfig {
  const pageExtensions = ["tsx", "ts", "jsx", "js"];
  if (phase === PHASE_DEVELOPMENT_SERVER) {
    pageExtensions.push("dev.tsx", "dev.ts");
  }

  return {
    pageExtensions,
    // Off (Task 19b). With Cache Components on, pages that were left stay in the
    // browser with their data, and the script policy of proxy.ts blocks every
    // script. A later version of Next may switch both on by itself: check then.
    cacheComponents: false,
    partialPrefetching: false,
    experimental: {
      // Asks AI tools to prepare reports for the makers of Next.
      agentFeedback: false,
    },
    poweredByHeader: false,
    turbopack: {
      rules: {
        "*.css": {
          loaders: ["@tailwindcss/turbopack"],
          as: "*.css",
        },
      },
    },
  };
}
