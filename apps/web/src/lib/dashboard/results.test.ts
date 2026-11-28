import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { minutesText } from "../../app/(app)/results-strip";
import { computeResults, monthPeriods, type Period } from "./results";

// The owner's "This month" numbers (decision Q10) and the dashboard design rules (DESIGN.md).

const nov: Period = { start: new Date("2026-11-01T06:00:00Z"), end: new Date("2026-12-01T07:00:00Z") };
const now = new Date("2026-11-20T18:00:00Z");

test("first response averages the time to our first email, counting the automatic estimate; unanswered leads are counted apart", () => {
  const r = computeResults(
    nov,
    {
      leads: [
        { id: "p1", contact_id: "c1", created_at: "2026-11-05T15:00:00Z" },
        { id: "p2", contact_id: "c2", created_at: "2026-11-06T15:00:00Z" },
        { id: "p3", contact_id: "c3", created_at: "2026-11-07T15:00:00Z" },
        { id: "p0", contact_id: "c0", created_at: "2026-10-20T15:00:00Z" }, // last month: not counted
      ],
      outbound: [
        { contact_id: "c1", occurred_at: "2026-11-05T15:01:00Z" }, // 1 minute (the automatic estimate)
        { contact_id: "c1", occurred_at: "2026-11-05T18:00:00Z" }, // later emails don't count
        { contact_id: "c2", occurred_at: "2026-11-06T15:05:00Z" }, // 5 minutes
        { contact_id: "c3", occurred_at: "2026-11-01T10:00:00Z" }, // before the lead arrived: not a response to it
      ],
      appointments: [],
      contracts: [],
    },
    now,
  );
  assert.equal(r.leads, 3);
  assert.equal(r.firstResponseMinutes, 3);
  assert.equal(r.unanswered, 1);
});

test("booking and signing rates use this month's leads and consultations; cancelled and future visits don't count", () => {
  const r = computeResults(
    nov,
    {
      leads: [
        { id: "p1", contact_id: "c1", created_at: "2026-11-02T15:00:00Z" },
        { id: "p2", contact_id: "c2", created_at: "2026-11-03T15:00:00Z" },
        { id: "p3", contact_id: "c3", created_at: "2026-11-04T15:00:00Z" },
        { id: "p4", contact_id: "c4", created_at: "2026-11-04T16:00:00Z" },
      ],
      outbound: [],
      appointments: [
        { project_id: "p1", start_at: "2026-11-10T17:00:00Z", status: "scheduled" },
        { project_id: "p2", start_at: "2026-11-11T17:00:00Z", status: "cancelled" },
        { project_id: "p3", start_at: "2026-11-25T17:00:00Z", status: "scheduled" }, // booked, not held yet
      ],
      contracts: [{ project_id: "p1", status: "signed", verified_at: null, signed_at: "2026-11-12T20:00:00Z", total: 12500 }],
    },
    now,
  );
  assert.equal(r.booked, 2, "p1 and p3 booked; p2 cancelled");
  assert.equal(r.consultations, 1, "only p1's visit has happened");
  assert.equal(r.signedAfterConsultation, 1);
  assert.equal(r.signedValue, 12500);
});

test("signed value counts work contracts signed online or verified in the month, by the date they were signed", () => {
  const r = computeResults(
    nov,
    {
      leads: [],
      outbound: [],
      appointments: [],
      contracts: [
        { project_id: "a", status: "verified", verified_at: "2026-11-15T20:00:00Z", signed_at: null, total: 8000 },
        { project_id: "b", status: "signed", verified_at: null, signed_at: "2026-11-16T20:00:00Z", total: 4000.5 },
        { project_id: "c", status: "signed", verified_at: null, signed_at: "2026-10-30T20:00:00Z", total: 9999 }, // October
      ],
    },
    now,
  );
  assert.equal(r.signedValue, 12000.5);
  assert.equal(r.signedJobs, 2);
});

test("months are calendar months in the client's time zone", () => {
  const { current, previous } = monthPeriods(new Date("2026-12-01T05:00:00Z"), "America/Edmonton"); // Nov 30, 10pm in Edmonton
  assert.equal(current.start.toISOString(), "2026-11-01T06:00:00.000Z");
  assert.equal(current.end.toISOString(), "2026-12-01T07:00:00.000Z");
  assert.equal(previous.start.toISOString(), "2026-10-01T06:00:00.000Z");
  const jan = monthPeriods(new Date("2027-01-15T12:00:00Z"), "America/Edmonton");
  assert.equal(jan.previous.start.toISOString(), "2026-12-01T07:00:00.000Z", "January compares with December");
});

test("response times read naturally", () => {
  assert.equal(minutesText(null), "—");
  assert.equal(minutesText(0.4), "Under 1 min");
  assert.equal(minutesText(14.6), "15 min");
  assert.equal(minutesText(150), "2.5 h");
  assert.equal(minutesText(3 * 1440), "3 days");
});

test("the results are for owners only", () => {
  const page = readFileSync(new URL("../../app/(app)/page.tsx", import.meta.url), "utf8");
  assert.match(page, /const results = me\?\.role === "owner" \? await loadResults/);
});

test("dashboard code uses the design tokens: no old brand colour names, and accent text uses the readable accent-ink", () => {
  const app = fileURLToPath(new URL("../../app", import.meta.url));
  const files: string[] = [];
  const walk = (d: string) => {
    for (const n of readdirSync(d)) {
      const p = join(d, n);
      if (statSync(p).isDirectory()) walk(p);
      else if (/\.tsx?$/.test(n)) files.push(p);
    }
  };
  walk(app);
  const bad = files.filter((f) => /\b(bg|text|border|ring|fill|stroke|outline|divide|from|to)-(walnut|cream|bronze|gold)\b|(?<![\w-])text-accent(?![\w-])/.test(readFileSync(f, "utf8")));
  assert.deepEqual(bad.map((f) => f.slice(app.length)), []);
  const css = readFileSync(new URL("../../app/globals.css", import.meta.url), "utf8");
  assert.match(css, /--accent-ink: color-mix\(in oklab, var\(--accent\) 65%, var\(--ink\)\)/);
  assert.match(readFileSync(new URL("../../app/client-accent.tsx", import.meta.url), "utf8"), /--accent:\$\{company\.colors\.accent\}/);
});
