import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { SupabaseClient } from "@supabase/supabase-js";
import { PLACEHOLDER_COMPANY } from "../company";
import { cronAuthorized } from "../automation/auth";
import { localHour } from "../region";
import { CONSENT_VERSION, marketingConsentText, recordMarketingConsent } from "./consent";
import { parseInquiry } from "./inquiry";
import { inReminderWindow } from "./reminders";

// Marketing consent on the website form (decision Q5) and the scheduled jobs on Vercel Cron (decision Q7).

const base = { submission_key: "k1", full_name: "Ann Lee", email: "ann@example.com", project_type: "new_installation", timeline: "asap" };
const read = (p: string) => readFileSync(new URL(p, import.meta.url), "utf8");

test("consent counts only when the visitor explicitly ticked the box", () => {
  const parse = (extra: object) => {
    const r = parseInquiry({ ...base, ...extra });
    assert.ok(r.ok);
    return r.ok ? r.value.marketing_consent : null;
  };
  assert.equal(parse({ marketing_consent: true }), true);
  for (const v of [undefined, false, "true", "yes", 1]) assert.equal(parse({ marketing_consent: v }), false, String(v));
});

test("the wording names the business, says what they will get and that they can unsubscribe", () => {
  const t = marketingConsentText({ ...PLACEHOLDER_COMPANY, name: "Acme Floors", city: "Halifax", region: "Nova Scotia" });
  assert.match(t, /Acme Floors, Halifax, Nova Scotia/);
  assert.match(t, /tips and offers by email/);
  assert.match(t, /unsubscribe at any time/);
});

test("the stored evidence is the exact wording shown, how it was given, and when", async () => {
  const rows: Record<string, unknown>[] = [];
  const db = { from: () => ({ insert: async (r: Record<string, unknown>) => (rows.push(r), { error: null }) }) } as unknown as SupabaseClient;
  await recordMarketingConsent(db, { contactId: "c1", email: " Ann@Example.com ", wording: "the words shown", submissionKey: "k1", ip: "203.0.113.9", userAgent: "UA" });
  const r = rows[0] as Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any
  assert.equal(r.address_normalized, "ann@example.com");
  assert.deepEqual([r.event_type, r.legal_basis, r.purpose, r.channel], ["granted", "express", "marketing", "email"]);
  assert.equal(r.evidence.wording, "the words shown");
  assert.equal(r.evidence.wording_version, CONSENT_VERSION);
  assert.ok(r.occurred_at);
});

test("the form shows the box unticked, only with wording from the app, and records consent only when ticked", () => {
  const widget = read("../../../public/embed.js");
  assert.match(widget, /consent: false \}/, "unticked by default");
  assert.match(widget, /\(consentText \? '<label class="consent"><input type="checkbox" data-check="consent"' \+ \(v\.consent \? " checked" : ""\)/);
  assert.match(widget, /marketing_consent: !!\(consentText && v\.consent\)/);
  assert.match(read("./process.ts"), /if \(q\.marketing_consent\)\s*await step\("marketing consent"/);
  assert.match(read("../../app/api/intake/route.ts"), /marketing_consent_text: marketingConsentText\(co\)/);
});

test("scheduled jobs: daily on Vercel Hobby (reminders at 16:00 UTC, inside the 9-12 local window); the app never double-sends", () => {
  const cron = JSON.parse(read("../../../vercel.json")).crons as { path: string; schedule: string }[];
  assert.deepEqual(cron, [
    { path: "/api/automation/lead-reminders", schedule: "0 16 * * *" },
    { path: "/api/automation/draft-notices", schedule: "0 17 * * *" },
  ]);
  const route = read("../../app/api/automation/lead-reminders/route.ts");
  assert.match(route, /if \(!inReminderWindow\(localHour\(new Date\(\), TZ\)\)\)/);
  // 16:00-16:59 UTC is 9-10am in Calgary in winter and 10-11am in summer: always inside the window.
  for (const t of ["2026-12-01T16:00:00Z", "2026-12-01T16:59:00Z", "2026-07-01T16:00:00Z", "2026-07-01T16:59:00Z"])
    assert.ok(inReminderWindow(localHour(new Date(t), "America/Edmonton")), t);
  assert.equal(inReminderWindow(8), false);
  assert.equal(inReminderWindow(12), false);
  // 16:00 UTC is 9am in Edmonton in winter and noon in Halifax.
  assert.equal(localHour(new Date("2026-12-01T16:00:00Z"), "America/Edmonton"), 9);
  assert.equal(localHour(new Date("2026-12-01T16:00:00Z"), "America/Halifax"), 12);
});

test("only Vercel's secret (or the shared n8n secret on POST) can start a scheduled job", () => {
  const saved = process.env.CRON_SECRET;
  try {
    process.env.CRON_SECRET = "a-long-enough-cron-secret";
    const req = (auth?: string) => new Request("https://app.example/x", { headers: auth ? { authorization: auth } : {} });
    assert.equal(cronAuthorized(req("Bearer a-long-enough-cron-secret")), true);
    assert.equal(cronAuthorized(req("Bearer wrong-secret-of-the-same-size")), false);
    assert.equal(cronAuthorized(req()), false);
    process.env.CRON_SECRET = "short";
    assert.equal(cronAuthorized(req("Bearer short")), false, "a weak secret never authorises");
  } finally {
    if (saved === undefined) delete process.env.CRON_SECRET;
    else process.env.CRON_SECRET = saved;
  }
});
