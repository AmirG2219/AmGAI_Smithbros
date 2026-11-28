// Where this client's business runs: its time zone and currency. Set once per client deployment through
// NEXT_PUBLIC_TIMEZONE and NEXT_PUBLIC_CURRENCY (public on purpose: screens in the browser format dates and money too).
// Everything that shows a date, time or amount uses these, so nothing assumes one city or country.

const zone = (process.env.NEXT_PUBLIC_TIMEZONE ?? "").trim();
const validZone = (() => {
  try {
    return zone ? (new Intl.DateTimeFormat("en", { timeZone: zone }), true) : false;
  } catch {
    return false;
  }
})();

export const TZ = validZone ? zone : "UTC";
export const CURRENCY = /^[A-Z]{3}$/.test((process.env.NEXT_PUBLIC_CURRENCY ?? "").trim()) ? process.env.NEXT_PUBLIC_CURRENCY!.trim() : "CAD";
export const LOCALE = "en-CA";

if (!validZone && typeof window === "undefined")
  console.warn(`[region] NEXT_PUBLIC_TIMEZONE ${zone ? `("${zone}") is not a valid time zone` : "is not set"}; showing times in UTC.`);

// Whole amounts for lists and summaries, e.g. "$12,500".
export const money = (n: number) => n.toLocaleString(LOCALE, { style: "currency", currency: CURRENCY, maximumFractionDigits: 0 });
// Exact amounts for contracts and quotes, e.g. "$12,500.00".
export const moneyExact = (n: number) => n.toLocaleString(LOCALE, { style: "currency", currency: CURRENCY });

// The city part of the time zone, for labels such as "Date and time (Edmonton)".
export const zoneCity = TZ === "UTC" ? "UTC" : (TZ.split("/").pop() ?? TZ).replaceAll("_", " ");

// The hour of the day (0-23) at `now` in a time zone, e.g. for "run at 9am local time".
export const localHour = (now: Date, tz: string = TZ) =>
  Number(new Intl.DateTimeFormat("en-US", { timeZone: tz, hour: "numeric", hourCycle: "h23" }).format(now));
