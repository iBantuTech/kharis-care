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
    experimental: {
      agentFeedback: true,
    },
    cacheComponents: true,
    partialPrefetching: true,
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
