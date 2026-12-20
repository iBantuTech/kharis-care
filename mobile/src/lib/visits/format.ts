// Dates and times as the carer reads them (Task 17), always in the phone's
// own time zone: the phone does not know the agency's (an open question, see
// mobile/docs/visit-screens.md). Saved and sent times are always UTC.
//
// Pure. Tested in mobile/tests/format.test.ts.

const DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

const two = (n: number) => String(n).padStart(2, '0');

// "09:05", always the 24-hour clock.
export function clockTime(ms: number | null): string {
  if (ms === null) return '--:--';
  const date = new Date(ms);
  return `${two(date.getHours())}:${two(date.getMinutes())}`;
}

// "Mon 21 Dec"
export function shortDay(ms: number): string {
  const date = new Date(ms);
  return `${DAYS[date.getDay()]} ${date.getDate()} ${MONTHS[date.getMonth()]}`;
}

// How many calendar days from today: 0 today, 1 tomorrow, -1 yesterday.
// Through UTC, so a day that is 23 or 25 hours long still counts as one.
export function daysFromToday(ms: number, now: number): number {
  const day = (value: number) => {
    const date = new Date(value);
    return Date.UTC(date.getFullYear(), date.getMonth(), date.getDate()) / 86_400_000;
  };
  return day(ms) - day(now);
}

// "Today", "Tomorrow", "Yesterday", or the day itself.
export function dayName(ms: number, now: number): string {
  const days = daysFromToday(ms, now);
  if (days === 0) return 'Today';
  if (days === 1) return 'Tomorrow';
  if (days === -1) return 'Yesterday';
  return shortDay(ms);
}

// "09:00 to 10:00", with the day when the visit ends on another one.
export function timeRange(start: number | null, end: number | null): string {
  const otherDay = start !== null && end !== null && daysFromToday(end, start) !== 0;
  return `${clockTime(start)} to ${clockTime(end)}${otherDay ? ` (${shortDay(end)})` : ''}`;
}

// A date of birth such as "1940-01-31" as "31 Jan 1940". It has no time, so
// it is read as text: a time zone must never move it by a day.
export function birthDate(value: string | null): string | null {
  const parts = /^(\d{4})-(\d{2})-(\d{2})/.exec(value ?? '');
  const month = parts && MONTHS[Number(parts[2]) - 1];
  return parts && month ? `${Number(parts[3])} ${month} ${parts[1]}` : null;
}
