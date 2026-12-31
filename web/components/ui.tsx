// The small pieces that every screen uses (Task 19b), so that they look and
// work the same everywhere. They take text and other pieces, never HTML.
//
// Plain on purpose. The logo and the final colours come later: change them here.

import type { ComponentProps, ReactNode } from 'react';

const BUTTONS = {
  main: 'bg-blue-800 text-white hover:bg-blue-900 disabled:bg-gray-600 aria-disabled:bg-gray-600',
  quiet: 'border border-gray-500 bg-white text-black hover:bg-gray-100 disabled:text-gray-600 aria-disabled:text-gray-600',
};

// type="button" unless told otherwise: a button must never send a form by
// accident.
export function Button({
  look = 'main',
  type = 'button',
  ...rest
}: Omit<ComponentProps<'button'>, 'className'> & { look?: keyof typeof BUTTONS }) {
  return <button type={type} className={`rounded px-4 py-2 ${BUTTONS[look]}`} {...rest} />;
}

export const LINK = 'text-blue-800 underline hover:text-blue-950';

// For a text box, a list and a day.
export const FIELD = 'mt-1 block w-full rounded border border-gray-500 bg-white px-3 py-2';

// The middle of the page, under the bar with the name.
export function PageBody({ children }: { children: ReactNode }) {
  return <main className="mx-auto w-full max-w-5xl p-6">{children}</main>;
}

// Something went wrong. Keep it on the page, also without words: a screen
// reader reads out only what appears inside something that was already there.
export function Problem({ children }: { children?: ReactNode }) {
  return (
    <p role="alert" className="font-medium text-red-800">
      {children}
    </p>
  );
}

// Good to know, nothing wrong.
export function Notice({ children }: { children: ReactNode }) {
  return <p className="rounded border border-gray-400 bg-gray-50 p-3">{children}</p>;
}
