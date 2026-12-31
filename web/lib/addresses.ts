// The addresses of the manager screens (Task 19b). An address is kept in the
// browser's history, so it holds a day or an id, never a name.
//
// Pure. Tested in web/tests/addresses.test.ts.

import { addDays, isRealDay } from './dates.ts';

// null: today, as the server sees it. The start address stays "today" when the
// clock passes midnight; an address with a day always means that day.
export function dayAddress(day: string | null): string {
  return day === null ? '/' : `/?day=${day}`;
}

// What the address asks for, or null for today. Not checked: isRealDay does it.
export function dayInAddress(search: string): string | null {
  return new URLSearchParams(search).get('day');
}

// Where "Previous day" and "Next day" go, or null: nowhere. The address changes
// at once, the screen a moment later, so the address counts: "Next day" pressed
// twice quickly goes two days on. shown: what the screen asked for, and its day.
// That day counts only when the screen shows today too. Right after "Today" it
// may still show another day, and then we wait for the server's.
export function dayToMoveTo(
  search: string,
  shown: { asked: string | null; day: string | null },
  count: number,
): string | null {
  const from = dayInAddress(search) ?? (shown.asked === null ? shown.day : null);
  if (!isRealDay(from)) return null;
  const to = addDays(from, count);
  return isRealDay(to) ? to : null;
}

// day: the day of the list, which the form offers first.
export function addVisitAddress(day: string | null): string {
  return day === null ? '/add-visit' : `/add-visit?day=${day}`;
}

// day: the list it was opened from, for the way back. A visit over midnight is
// on two lists.
export function visitAddress(visitId: string, day: string): string {
  return `/visit/${visitId}?day=${day}`;
}
