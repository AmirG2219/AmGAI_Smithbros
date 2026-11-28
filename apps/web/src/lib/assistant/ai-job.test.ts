import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { SupabaseClient } from "@supabase/supabase-js";
import { PLACEHOLDER_COMPANY, type Company } from "../company";
import { draftReply } from "./draft";
import { notifyOwnerOfDrafts, QUIET_MINUTES } from "./notify-owner";
import { DEFAULT_PLAYBOOK, HARD_RULES, mission, nextStepFor, parsePlaybook } from "./playbook";
import { situationFor } from "./situation";

// The AI's job (docs/decisions, AI-1 to AI-6): a mission, a next step per stage, the customer's stage from records,
// drafts on arrival and bundled notices to the owner. Runs against in-memory stand-ins and a stubbed fetch.

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>;

// Just enough of Supabase for these modules: filters, ordering by one column, limits, updates and simple embeds.
function fakeDb(t: Record<string, Row[]>) {
  const from = (table: string) => {
    const filters: ((r: Row) => boolean)[] = [];
    let patch: Row | null = null;
    let sort: { k: string; asc: boolean } | null = null;
    let max = Infinity;
    const b: any = {
      select: () => b,
      eq: (k: string, v: unknown) => (filters.push((r) => r[k] === v), b),
      is: (k: string, v: unknown) => (filters.push((r) => (r[k] ?? null) === v), b),
      not: (k: string, _op: string, v: unknown) => (filters.push((r) => (r[k] ?? null) !== v), b),
      in: (k: string, v: unknown[]) => (filters.push((r) => v.includes(r[k])), b),
      gte: (k: string, v: string) => (filters.push((r) => String(r[k]) >= v), b),
      order: (k: string, o?: { ascending?: boolean }) => ((sort = { k, asc: o?.ascending !== false }), b),
      limit: (n: number) => ((max = n), b),
      update: (p: Row) => ((patch = p), b),
      maybeSingle: () => run().then((r) => ({ data: r.data[0] ?? null, error: null })),
      then: (res: any, rej: any) => run().then(res, rej),
    };
    async function run() {
      let hit = (t[table] ?? []).filter((r) => filters.every((f) => f(r)));
      if (patch) {
        for (const r of hit) Object.assign(r, patch);
        return { data: hit, error: null };
      }
      if (sort) {
        const { k, asc } = sort;
        hit = [...hit].sort((a, b) => (String(a[k]) < String(b[k]) ? (asc ? -1 : 1) : String(a[k]) > String(b[k]) ? (asc ? 1 : -1) : 0));
      }
      if (table === "email_drafts")
        hit = hit.map((d) => {
          const m = (t.messages ?? []).find((x) => x.id === d.message_id);
          const conv = m && (t.conversations ?? []).find((c) => c.id === m.conversation_id);
          return { ...d, messages: m ? { ...m, conversations: conv ? { contact_id: conv.contact_id } : null } : null };
        });
      return { data: hit.slice(0, max), error: null };
    }
    return b;
  };
  return { from } as unknown as SupabaseClient;
}

const acme: Company = { ...PLACEHOLDER_COMPANY, name: "Acme Floors", description: "a flooring company", city: "Halifax", region: "Nova Scotia" };

// ---- Mission and playbook ----

test("one mission names the company and the goal, and forbids invented facts", () => {
  const m = mission(acme);
  assert.match(m, /Acme Floors, a flooring company in Halifax, Nova Scotia/);
  assert.match(m, /booked consultation/);
  assert.match(m, /signed job/);
  assert.match(m, /never invent/i);
  assert.match(HARD_RULES, /money, discounts, complaints/);
});

test("each stage has its own next step; a client can change some steps, unknown keys and blanks are ignored", () => {
  assert.equal(nextStepFor(DEFAULT_PLAYBOOK, { kind: "project", stage: "estimate_sent" }), DEFAULT_PLAYBOOK.estimate_sent);
  assert.match(DEFAULT_PLAYBOOK.agreement_sent, /sign/);
  const p = parsePlaybook({ site_visit_completed: "We quote by phone; offer a call.", nonsense: "x", lost: "  " });
  assert.equal(p.site_visit_completed, "We quote by phone; offer a call.");
  assert.equal(p.lost, DEFAULT_PLAYBOOK.lost);
  assert.equal((p as Record<string, string>).nonsense, undefined);
});

test("when it is not certain which project an email is about, the next step is to ask, never to guess", () => {
  assert.match(nextStepFor(DEFAULT_PLAYBOOK, { kind: "known_customer", openStages: ["new", "final_quote_sent"] }), /ask them/);
  assert.match(nextStepFor(DEFAULT_PLAYBOOK, { kind: "known_customer", openStages: ["estimate_sent"] }), /ask\.\)$/);
  assert.match(nextStepFor(DEFAULT_PLAYBOOK, { kind: "unknown_sender" }), /new lead/);
});

// ---- The customer's stage, from records only ----

test("the stage comes from the conversation's linked project; otherwise the customer's open projects are background; unknown senders are possible leads", async () => {
  const db = fakeDb({
    projects: [
      { id: "p1", contact_id: "c1", project_type: "sand_refinish", stage: "final_quote_sent", created_at: "2026-10-01", estimates: [], appointments: [], contacts: { first_name: "Ann" } },
      { id: "p2", contact_id: "c1", project_type: "new_installation", stage: "won", created_at: "2026-01-01" },
    ],
    contacts: [{ id: "c1", first_name: "Ann", last_name: "Lee" }],
  });
  const linked = await situationFor(db, { contact_id: "c1", project_id: "p1" });
  assert.deepEqual(linked.situation, { kind: "project", stage: "final_quote_sent" });
  assert.match(linked.facts ?? "", /final quote sent/);

  const unlinked = await situationFor(db, { contact_id: "c1", project_id: null });
  assert.deepEqual(unlinked.situation, { kind: "known_customer", openStages: ["final_quote_sent"] }, "won and lost projects are not open");
  assert.match(unlinked.facts ?? "", /not linked to one/);

  assert.deepEqual((await situationFor(db, { contact_id: null, project_id: null })).situation, { kind: "unknown_sender" });
});

// ---- What the AI is told ----

const realFetch = globalThis.fetch;
const saved = { ...process.env };
let requests: Row[] = [];
beforeEach(() => {
  requests = [];
  Object.assign(process.env, { OPENAI_API_KEY: "test", RESEND_API_KEY: "test", EMAIL_SENDING_ENABLED: "true", ALERT_EMAILS: "owner@example.com", APP_URL: "https://app.example", EMAIL_FROM: "Acme <noreply@example.com>" });
  globalThis.fetch = (async (url: string, init: { body: string }) => {
    const body = JSON.parse(init.body);
    requests.push({ url: String(url), body });
    if (String(url).includes("openai"))
      return new Response(JSON.stringify({ choices: [{ message: { tool_calls: [{ function: { arguments: JSON.stringify({ subject: "Re: Hi", body: "Hi Ann,\n\nThanks!", needs_input: [] }) } }] } }] }), { status: 200 });
    return new Response(JSON.stringify({ id: "email-1" }), { status: 200 });
  }) as unknown as typeof fetch;
});
afterEach(() => {
  globalThis.fetch = realFetch;
  process.env = { ...saved };
});

test("a reply draft is given the mission, the hard rules and this customer's next step", async () => {
  await draftReply({
    company: acme,
    nextStep: DEFAULT_PLAYBOOK.agreement_sent,
    originalSubject: "Question",
    thread: [{ direction: "inbound", who: "Ann", date: "today", text: "Is the deposit refundable?" }],
    facts: "Where they are with us: agreement sent",
    knowledge: { signature: null, faqs: [], voices: [], rules: [] },
    bookingUrl: null,
  });
  const msgs = requests.find((r) => r.url.includes("openai"))!.body.messages;
  assert.match(msgs[0].content, /Your mission: help Acme Floors/);
  assert.match(msgs[0].content, /end with the step in <next_step>/);
  assert.match(msgs[0].content, /money, discounts, complaints/);
  assert.match(msgs[1].content, /<next_step>\nHelp them review the agreement and ask them to sign it/);
});

// ---- Owner notices ----

const now = new Date("2026-11-28T15:00:00Z");
const minutesAgo = (m: number) => new Date(now.getTime() - m * 60_000).toISOString();
const seed = (): Record<string, Row[]> => ({
  conversations: [
    { id: "k1", contact_id: "c1" }, // a known customer
    { id: "k2", contact_id: null }, // unknown sender, sorted as a lead
    { id: "k3", contact_id: null }, // a supplier
  ],
  messages: [
    { id: "m1", conversation_id: "k1", from_name: "Ann", from_address: "ann@example.com", subject: "Deposit", summary: "Asks about the deposit", category: "quote_or_contract" },
    { id: "m2", conversation_id: "k2", from_name: null, from_address: "new@example.com", subject: "Quote?", summary: "Wants a quote", category: "lead_reply" },
    { id: "m3", conversation_id: "k3", from_name: "Supplier", from_address: "s@supplier.example", subject: "Invoice", summary: "Invoice attached", category: "supplier" },
  ],
  email_drafts: [
    { id: "d1", message_id: "m1", status: "draft", source: "ai", notified_at: null, body_text: "Hi Ann, the deposit…", created_at: minutesAgo(3) },
    { id: "d2", message_id: "m2", status: "draft", source: "ai", notified_at: null, body_text: "Hi, thanks for asking…", created_at: minutesAgo(2) },
    { id: "d3", message_id: "m3", status: "draft", source: "ai", notified_at: null, body_text: "Thanks for the invoice…", created_at: minutesAgo(1) },
  ],
});

test("the owner gets one email for all waiting customer and lead replies, with a link to each; suppliers are left out", async () => {
  const t = seed();
  const r = await notifyOwnerOfDrafts(fakeDb(t), now);
  assert.equal(r.sent, 2);
  const mails = requests.filter((x) => x.url.includes("resend"));
  assert.equal(mails.length, 1, "bundled into one email");
  assert.deepEqual(mails[0].body.to, ["owner@example.com"]);
  assert.match(mails[0].body.subject, /2 replies ready to approve/);
  assert.match(mails[0].body.text, /https:\/\/app\.example\/inbox\?e=m1/);
  assert.match(mails[0].body.text, /Nothing is sent until you approve it/);
  assert.doesNotMatch(mails[0].body.text, /Supplier|invoice/i);
  assert.deepEqual(t.email_drafts.map((d) => !!d.notified_at), [true, true, false]);
});

test("bundling: within the quiet period after a notice, new drafts wait; each draft is announced only once", async () => {
  const t = seed();
  t.email_drafts[2].notified_at = minutesAgo(QUIET_MINUTES - 1); // a notice just went out
  assert.equal((await notifyOwnerOfDrafts(fakeDb(t), now)).sent, 0);
  t.email_drafts[2].notified_at = minutesAgo(QUIET_MINUTES + 1);
  assert.equal((await notifyOwnerOfDrafts(fakeDb(t), now)).sent, 2);
  assert.equal((await notifyOwnerOfDrafts(fakeDb(t), new Date(now.getTime() + 60 * 60_000))).sent, 0, "nothing new to announce");
});

test("no recipients or email switched off: nothing is sent and nothing is marked announced", async () => {
  delete process.env.ALERT_EMAILS;
  const t = seed();
  assert.equal((await notifyOwnerOfDrafts(fakeDb(t), now)).sent, 0);
  assert.ok(t.email_drafts.every((d) => d.notified_at === null));
  assert.equal(requests.length, 0);
});

test("new mail is sorted, drafted and announced without anyone opening the Inbox", () => {
  const read = (f: string) => readFileSync(new URL(f, import.meta.url), "utf8");
  assert.match(read("../../app/api/inbound/email/route.ts"), /after\(\(\) => handleArrival\(db, stored\.id!\)\)/);
  const arrival = read("./arrival.ts");
  assert.match(arrival, /analyzeStoredEmail[\s\S]*createOrRefreshDraft[\s\S]*notifyOwnerOfDrafts/);
  assert.match(arrival, /spam_or_marketing/);
});
