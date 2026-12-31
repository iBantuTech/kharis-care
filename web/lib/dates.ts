// Days and times on the manager screens (Task 19b), always in the AGENCY's
// time zone, which comes from the server. The laptop's own zone plays no part.
//
// A "day" is text such as "2026-12-30"; a "clock" is text such as "09:00"; a
// moment is milliseconds since 1970 (UTC). Nothing here reads the time now.
//
// Pure. Tested in web/tests/dates.test.ts with the laptop in three zones.

const DAY_NAMES = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
const MONTH_NAMES = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

const ONE_DAY_MS = 86_400_000;

// --- Reading -------------------------------------------------------------------

// A time from the server, such as "2026-12-30T09:00:00.123456+00:00", as a
// moment, or null. A time without its offset is refused: the browser would
// read it in the laptop's zone.
export function readTime(value: unknown): number | null {
  if (typeof value !== 'string') return null;
  const parts = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})$/.exec(value);
  if (!parts) return null;
  const ms = Date.parse(`${parts[1]}${(parts[2] ?? '').slice(0, 4)}${parts[3]}`);
  return Number.isNaN(ms) ? null : ms;
}

// A day that exists, in the years the server accepts. "2027-02-30" is not one.
export function isRealDay(value: unknown): value is string {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  if (value < '2000-01-01' || value > '2100-12-31') return false;
  const ms = Date.parse(`${value}T00:00:00Z`);
  return !Number.isNaN(ms) && new Date(ms).toISOString().startsWith(value);
}

export function isRealClock(value: unknown): value is string {
  return typeof value === 'string' && /^([01]\d|2[0-3]):[0-5]\d$/.test(value);
}

// A time zone this browser knows, such as "Europe/London".
export function isRealZone(value: unknown): value is string {
  if (typeof value !== 'string' || value === '') return false;
  try {
    new Intl.DateTimeFormat('en-GB', { timeZone: value });
    return true;
  } catch {
    return false;
  }
}

// --- From a moment to a day and a clock ------------------------------------------

const formats = new Map<string, Intl.DateTimeFormat>();

function formatFor(zone: string): Intl.DateTimeFormat {
  let format = formats.get(zone);
  if (!format) {
    format = new Intl.DateTimeFormat('en-GB', {
      timeZone: zone,
      hourCycle: 'h23',
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
    });
    formats.set(zone, format);
  }
  return format;
}

function wallTime(ms: number, zone: string): { day: string; clock: string } {
  const parts: Record<string, string> = {};
  for (const { type, value } of formatFor(zone).formatToParts(ms)) parts[type] = value;
  return {
    day: `${parts.year}-${parts.month}-${parts.day}`,
    clock: `${parts.hour}:${parts.minute}`,
  };
}

export function dayIn(ms: number, zone: string): string {
  return wallTime(ms, zone).day;
}

// "09:05", always the 24-hour clock.
export function clockIn(ms: number, zone: string): string {
  return wallTime(ms, zone).clock;
}

// --- Days ------------------------------------------------------------------------

// Counted through UTC, where every day is 24 hours long, so a day on which the
// clocks change is never skipped or shown twice.
export function addDays(day: string, count: number): string {
  const ms = Date.parse(`${day}T00:00:00Z`) + count * ONE_DAY_MS;
  return new Date(ms).toISOString().slice(0, 10);
}

function dayParts(day: string): { name: string; date: number; month: string; year: string } {
  const date = new Date(`${day}T00:00:00Z`);
  return {
    name: DAY_NAMES[date.getUTCDay()],
    date: date.getUTCDate(),
    month: MONTH_NAMES[date.getUTCMonth()],
    year: day.slice(0, 4),
  };
}

// "Wednesday 30 December 2026"
export function longDay(day: string): string {
  const { name, date, month, year } = dayParts(day);
  return `${name} ${date} ${month} ${year}`;
}

// "Wed 30 Dec 2026"
export function shortDay(day: string): string {
  const { name, date, month, year } = dayParts(day);
  return `${name.slice(0, 3)} ${date} ${month.slice(0, 3)} ${year}`;
}

// --- Words for times -----------------------------------------------------------------

// "09:00 to 10:00". When the end is on another day, both dates are shown.
export function timeRange(start: number, end: number, zone: string): string {
  const from = wallTime(start, zone);
  const to = wallTime(end, zone);
  if (from.day === to.day) return `${from.clock} to ${to.clock}`;
  return `${shortDay(from.day)} ${from.clock} to ${shortDay(to.day)} ${to.clock}`;
}

// "14:03", with its date when that is not the day the reader is looking at.
export function clockBeside(ms: number, zone: string, shownDay: string): string {
  const { day, clock } = wallTime(ms, zone);
  return day === shownDay ? clock : `${clock} on ${shortDay(day)}`;
}

// --- From a day and a clock to a moment --------------------------------------------------

// Every moment at which the clocks in this zone show this day and time, oldest
// first: usually one; none when the clocks jump over it; two when it happens
// twice. The caller refuses none and asks about two.
//
// The offsets one day before and one day after cover both sides of a change;
// each candidate is then checked by turning it back into a day and a clock.
export function momentsOf(day: string, clock: string, zone: string): number[] {
  const asIfUtc = Date.parse(`${day}T${clock}:00Z`);
  const moments = new Set<number>();
  for (const near of [asIfUtc - ONE_DAY_MS, asIfUtc + ONE_DAY_MS]) {
    const wall = wallTime(near, zone);
    const offset = Date.parse(`${wall.day}T${wall.clock}:00Z`) - near;
    const moment = asIfUtc - offset;
    const back = wallTime(moment, zone);
    if (back.day === day && back.clock === clock) moments.add(moment);
  }
  return [...moments].sort((a, b) => a - b);
}
