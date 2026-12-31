// The addresses of the manager screens (Task 19b). An address is kept in the
// browser's history, so it holds a day or an id, never a name.
//
// Pure. Tested in web/tests/addresses.test.ts.

// null: today, as the server sees it. The start address stays "today" when the
// clock passes midnight; an address with a day always means that day.
export function dayAddress(day: string | null): string {
  return day === null ? '/' : `/?day=${day}`;
}

// What the address asks for, or null for today. Not checked: isRealDay does it.
export function dayInAddress(search: string): string | null {
  return new URLSearchParams(search).get('day');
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
