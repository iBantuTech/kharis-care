import type { Metadata } from "next";
import { connection } from "next/server";

import { SessionGate } from "@/components/session-gate";

import "./globals.css";

// The same on every page: a title is kept in the browser's history, so it never
// says which client or visit is open.
export const metadata: Metadata = {
  title: "Kharis Care",
};

export default async function RootLayout({ children }: LayoutProps<"/">) {
  // Every page is drawn when it is asked for: a page made at build time cannot
  // carry the one-time code that its scripts need (proxy.ts).
  await connection();
  return (
    <html lang="en">
      <body>
        <SessionGate>{children}</SessionGate>
      </body>
    </html>
  );
}
