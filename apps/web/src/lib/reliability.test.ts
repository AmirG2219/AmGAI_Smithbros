import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { NextRequest } from "next/server";
import type { SupabaseClient } from "@supabase/supabase-js";
import { sendApprovedEstimate, type EstimateRow, type EstimateStore } from "./leads/estimate-approval";
import { sendApprovedDraft } from "./assistant/send";
import { parseInbound } from "./assistant/inbound";
import { recordSignedReturn, verifySigned } from "./agreements/review";
import { sendRecordedEmail } from "./email/record";
import { processInquiry } from "./leads/process";
import { POST as inboundPOST } from "../app/api/inbound/email/route";

// Reliability audit. Tests marked `todo` assert the DESIRED behaviour for a defect found in the audit: they fail today, do not
// fail the run, and will pass once the defect is fixed. Everything else here passes and guards behaviour that is already correct.
// Everything runs against in-memory stand-ins and a stubbed fetch: no database, no network, no real email.

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>;
type Tables = Record<string, Row[]>;

function fakeDb(seed: Tables, opts: { files?: Set<string> } = {}) {
  const t: Tables = { events: [], final_quotes: [], contacts: [], agreements: [], agreement_documents: [], projects: [], settings: [], assistant_knowledge: [], email_drafts: [], conversations: [], messages: [], message_deliveries: [], signature_requests: [], ...seed };
  const failUpdate = new Set<string>();
  const files = opts.files ?? new Set<string>();
  const failInsert = new Set<string>();
  const from = (table: string) => {
    let op: "select" | "update" | "insert" = "select";
    let patch: Row = {};
    let ins: Row[] = [];
    const filters: ((r: Row) => boolean)[] = [];
    const b: any = {
      select: () => b,
      eq: (k: string, v: unknown) => (filters.push((r) => r[k] === v), b),
      is: (k: string, v: unknown) => (filters.push((r) => (r[k] ?? null) === v), b),
      in: (k: string, v: unknown[]) => (filters.push((r) => v.includes(r[k])), b),
      order: () => b,
      limit: () => b,
      update: (p: Row) => ((op = "update"), (patch = p), b),
      insert: (r: Row | Row[]) => ((op = "insert"), (ins = Array.isArray(r) ? r : [r]), b),
      maybeSingle: () => run().then((r) => ({ data: r.data?.[0] ?? null, error: r.error })),
      single: () => run().then((r) => ({ data: r.data?.[0] ?? null, error: r.error })),
      then: (res: any, rej: any) => run().then(res, rej),
    };
    async function run(): Promise<{ data?: Row[]; error?: { message: string; code?: string } }> {
      if (op === "insert") {
        if (failInsert.has(table)) return { error: { message: `${table}: insert failed` } };
        const made = ins.map((r) => ({ id: `${table}-${t[table].length + 1}`, ...r }));
        t[table].push(...made);
        return { data: made };
      }
      // mail_messages is the database view: a message with its conversation's links.
      const rows =
        table === "mail_messages"
          ? t.messages.map((m) => {
              const c = t.conversations.find((x) => x.id === m.conversation_id) ?? ({} as Row);
              return { ...m, contact_id: c.contact_id ?? null, project_id: c.project_id ?? null, provider_thread_id: c.provider_thread_id ?? null };
            })
          : t[table];
      let hit: Row[] = rows.filter((r) => filters.every((f) => f(r)));
      if (op === "update") {
        if (failUpdate.has(table)) return { error: { message: `${table}: update failed` } };
        for (const r of hit) Object.assign(r, patch);
        return { data: hit };
      }
      if (table === "agreements") hit = hit.map((a) => ({ ...a, agreement_documents: t.agreement_documents.filter((d) => d.agreement_id === a.id) }));
      if (table === "projects") hit = hit.map((p) => ({ ...p, contacts: null }));
      return { data: hit };
    }
    return b;
  };
  const storage = {
    from: () => ({
      remove: async (paths: string[]) => (paths.forEach((p) => files.delete(p)), { error: null }),
      upload: async (path: string) => {
        if (files.has(path)) return { error: new Error("The resource already exists") };
        files.add(path);
        return { error: null };
      },
    }),
  };
  return { db: { from, storage } as unknown as SupabaseClient, t, failUpdate, failInsert, files };
}

const realFetch = globalThis.fetch;
const saved = { ...process.env };
let calls: { url: string; body: Row }[] = [];
beforeEach(() => {
  calls = [];
  Object.assign(process.env, {
    EMAIL_SENDING_ENABLED: "true", RESEND_API_KEY: "test-key", EMAIL_FROM: "Smith Bros <noreply@example.test>", INBOX_ADDRESS: "shared@example.test",
    GMAIL_SEND_WEBHOOK_URL: "https://gmail-sender.example.test/send", GMAIL_SEND_SECRET: "test-secret",
  });
  globalThis.fetch = (async (url: string, init: { body: string }) => {
    calls.push({ url: String(url), body: JSON.parse(init.body) });
    return new Response(JSON.stringify({ id: "prov-1", threadId: "thr-1" }), { status: 200 });
  }) as unknown as typeof fetch;
});
afterEach(() => {
  globalThis.fetch = realFetch;
  process.env = { ...saved };
});

// ---- Inbound webhook and parsing ----

const hook = (headers: Record<string, string>, body: unknown) =>
  inboundPOST(new NextRequest("http://localhost/api/inbound/email", { method: "POST", headers, body: JSON.stringify(body) }));

test("inbound webhook: wrong, missing or weak secret is refused before anything is read or stored", async () => {
  process.env.INBOUND_WEBHOOK_SECRET = "a-long-enough-shared-secret";
  assert.equal((await hook({}, {})).status, 401);
  assert.equal((await hook({ "x-webhook-secret": "wrong-secret-of-same-len!" }, {})).status, 401);
  process.env.INBOUND_WEBHOOK_SECRET = "short";
  assert.equal((await hook({ "x-webhook-secret": "short" }, {})).status, 401, "a weak configured secret never authorises");
  delete process.env.INBOUND_WEBHOOK_SECRET;
  assert.equal((await hook({ "x-webhook-secret": "" }, {})).status, 401, "no configured secret means closed, not open");
});

test("inbound webhook: valid secret, bad payload is a 400; mail from our own address is ignored without touching the database", async () => {
  process.env.INBOUND_WEBHOOK_SECRET = "a-long-enough-shared-secret";
  const h = { "x-webhook-secret": "a-long-enough-shared-secret" };
  assert.equal((await hook(h, { subject: "no id" })).status, 400);
  const r = await hook(h, { provider_message_id: "m1", from_address: "Shared@Example.test", received_at: "2026-10-01T00:00:00Z" });
  assert.deepEqual(await r.json(), { ok: true, ignored: "own address" });
});

test("inbound parsing: a sender is required, names and files are made safe, nothing is trusted from the sender", () => {
  assert.equal(parseInbound({ provider_message_id: "m", from_address: "not-an-address" }).ok, false);
  const p = parseInbound({ provider_message_id: "m", from: 'Ann Lee <ANN@Example.com>', attachments: [{ filename: "../../etc/passwd", content_type: "text/html", size: 5 }] });
  assert.ok(p.ok);
  if (p.ok) {
    assert.equal(p.value.from_address, "ann@example.com");
    assert.equal(p.value.attachments[0].filename, ".._.._etc_passwd");
  }
});

// ---- Agreement operations interrupted and repeated ----

const ag = (status: string, type = "work_contract") => ({
  agreements: [{ id: "a1", project_id: "p1", document_type: type, status }],
  projects: [{ id: "p1", contact_id: "c1", stage: "agreement_sent" }],
});
const pdf = Buffer.from("%PDF-1.4 test");

test("verification interrupted after the document was reviewed can be retried: one verified agreement, one history entry", async () => {
  const s = fakeDb({ ...ag("returned"), agreement_documents: [{ id: "d1", agreement_id: "a1", document_kind: "signed_return", revision_number: 1, verified_at: null }] });
  s.failUpdate.add("agreements");
  await assert.rejects(() => verifySigned(s.db, "u1", "a1", "checked"));
  assert.equal(s.t.agreements[0].status, "returned");
  s.failUpdate.clear();
  await verifySigned(s.db, "u1", "a1", "checked");
  await verifySigned(s.db, "u1", "a1", "checked");
  assert.equal(s.t.agreements[0].status, "verified");
  assert.equal(s.t.events.filter((e) => e.event_type === "agreement.verified").length, 1);
});

test("a signed copy is refused for a draft or cancelled agreement and when it is not a PDF", async () => {
  for (const status of ["draft", "cancelled", "superseded"]) {
    const s = fakeDb(ag(status));
    await assert.rejects(() => recordSignedReturn(s.db, "u1", "a1", pdf), /generated, sent or returned/);
    assert.equal(s.t.agreement_documents.length, 0);
  }
  const s = fakeDb(ag("sent"));
  await assert.rejects(() => recordSignedReturn(s.db, "u1", "a1", Buffer.from("<html>")), /Only PDF/);
  await assert.rejects(() => recordSignedReturn(s.db, "u1", "a1", Buffer.alloc(0)), /Choose a signed PDF/);
});

test("a signed upload is evidence only: it marks the agreement returned, never verified, and never touches the project stage", async () => {
  const s = fakeDb({ ...ag("sent"), agreement_documents: [] });
  await recordSignedReturn(s.db, "u1", "a1", pdf);
  assert.equal(s.t.agreements[0].status, "returned");
  assert.equal(s.t.agreement_documents[0].verified_at, undefined);
  assert.equal(s.t.projects[0].stage, "agreement_sent");
});

test("a signed-copy upload whose database insert fails can be retried: the stray file is removed and never blocks the next attempt", async () => {
  const s = fakeDb({ ...ag("sent"), agreement_documents: [] });
  s.failInsert.add("agreement_documents");
  await assert.rejects(() => recordSignedReturn(s.db, "u1", "a1", pdf));
  assert.equal(s.files.size, 0, "no file is left behind that nothing records");
  s.failInsert.clear();
  await recordSignedReturn(s.db, "u1", "a1", pdf);
  assert.equal(s.t.agreements[0].status, "returned");
  assert.equal(s.t.agreement_documents.length, 1);
  // Even if cleanup had not happened, a leftover file cannot collide: every upload gets its own path.
  s.files.add(`p1/a1/signed-r2-deadbeef.pdf`);
  await recordSignedReturn(s.db, "u1", "a1", pdf);
  assert.equal(s.t.agreement_documents.length, 2);
});

// ---- Email accepted by the provider, then a later step fails ----

const row = (over: Partial<EstimateRow> = {}): EstimateRow => ({
  id: "e1", project_id: "p1", revision_number: 1, status: "approved", price_min: 1000, price_max: 2000, pricing_version: "v1",
  pricing_snapshot: { is_placeholder: false, status: "approved" }, input_snapshot: {}, approved_at: "2026-10-01T00:00:00Z", sent_at: null, ...over,
});

test("estimate: a provider failure or skip leaves the estimate approved and unsent", async () => {
  for (const status of ["failed", "skipped"] as const) {
    const e = row();
    const store: EstimateStore = { load: async () => e, latestRevision: async () => 1, transition: async () => { e.status = "sent"; return true; } };
    const r = await sendApprovedEstimate(store, { estimateId: "e1", projectId: "p1", emailEnabled: true, deliver: async () => (status === "failed" ? { status, code: "http_500" } : { status, reason: "demo" }) });
    assert.equal(r.ok, false);
    assert.equal(e.status, "approved");
  }
});

test("estimate emailed, then saving 'sent' fails: reported as sent but unrecorded (never as failed), emailed once", async () => {
  const e = row();
  let delivered = 0;
  const store: EstimateStore = { load: async () => e, latestRevision: async () => 1, transition: async () => { throw new Error("db down"); } };
  const r = await sendApprovedEstimate(store, { estimateId: "e1", projectId: "p1", emailEnabled: true, deliver: async () => (delivered++, { status: "sent", providerId: "p", messageId: "m" }) });
  assert.equal(delivered, 1);
  assert.equal(r.ok, true, "the customer has the email, so the result must say so");
  assert.deepEqual(r, { ok: true, revision: 1, recorded: false });
});

const draftSeed = () => ({
  settings: [{ key: "demo_mode", value: { enabled: false, recipient_allowlist: [] } }],
  conversations: [{ id: "k1", contact_id: "c1", project_id: null, provider_thread_id: "thr-0" }],
  messages: [{ id: "e1", conversation_id: "k1", direction: "inbound", from_address: "ann@example.com", from_name: "Ann", provider: "gmail", provider_message_id: "gm1", status: "open" }],
  email_drafts: [{ id: "d1", status: "approved", subject: "Re: Hi", body_text: "Thanks", message_id: "e1" }],
});

test("Gmail reply: not configured, or the sender refusing, never marks the draft sent", async () => {
  delete process.env.GMAIL_SEND_WEBHOOK_URL;
  const a = fakeDb(draftSeed());
  assert.equal((await sendApprovedDraft(a.db, "d1", "u1", "Paul")).ok, false);
  assert.equal(a.t.email_drafts[0].status, "approved");
  assert.equal(calls.length, 0);

  process.env.GMAIL_SEND_WEBHOOK_URL = "https://gmail-sender.example.test/send";
  globalThis.fetch = (async () => new Response(JSON.stringify({ error: "nope" }), { status: 500 })) as unknown as typeof fetch;
  const b = fakeDb(draftSeed());
  const r = await sendApprovedDraft(b.db, "d1", "u1", "Paul");
  assert.equal(r.ok, false);
  assert.equal(b.t.email_drafts[0].status, "failed");
  assert.equal(b.t.messages.length, 1, "no 'sent' copy is stored");
  assert.equal(b.t.message_deliveries.length, 0);
});

test("Gmail reply: success marks the draft sent, stores our reply once in the same conversation with its delivery, and closes the original", async () => {
  const s = fakeDb(draftSeed());
  assert.equal((await sendApprovedDraft(s.db, "d1", "u1", "Paul")).ok, true);
  assert.equal(s.t.email_drafts[0].status, "sent");
  const out = s.t.messages.filter((m) => m.direction === "outbound");
  assert.equal(out.length, 1);
  assert.equal(out[0].conversation_id, "k1");
  assert.deepEqual([out[0].provider, out[0].provider_message_id, out[0].to_addresses], ["gmail", "prov-1", ["ann@example.com"]]);
  assert.equal(s.t.messages[0].status, "handled");
  assert.equal(s.t.message_deliveries.length, 1);
  assert.deepEqual([s.t.message_deliveries[0].status, s.t.message_deliveries[0].idempotency_key], ["submitted", "gmail-draft:d1"]);
  // Approving again does nothing: a sent draft is not sent twice.
  assert.equal((await sendApprovedDraft(s.db, "d1", "u1", "Paul")).ok, false);
  assert.equal(calls.length, 1);
});

test("DEFECT: Gmail reply sent, then the draft update fails silently: the call reports success while the draft is still 'approved' and can be sent again", { todo: "sendApprovedDraft ignores the error of its post-send updates" }, async () => {
  const s = fakeDb(draftSeed());
  s.failUpdate.add("email_drafts");
  const r = await sendApprovedDraft(s.db, "d1", "u1", "Paul");
  assert.equal(calls.length, 1);
  assert.ok(!r.ok || s.t.email_drafts[0].status === "sent", "either report the problem or leave the draft sent");
});

test("DEFECT: customer email accepted by the provider but the delivery record update fails: the record still says 'queued' with no provider id", { todo: "sendRecordedEmail does not check the error of its post-send updates" }, async () => {
  const s = fakeDb({ settings: [{ key: "demo_mode", value: { enabled: false, recipient_allowlist: [] } }] });
  s.failUpdate.add("message_deliveries");
  const r = await sendRecordedEmail({ db: s.db, contactId: "c1", projectId: "p1", to: "ann@example.com", mail: { subject: "S", html: "x", text: "x" }, idempotencyKey: "k1" });
  assert.equal(r.status, "sent");
  assert.equal(s.t.message_deliveries[0].status, "submitted");
});

// ---- Intake after the lead is saved ----

test("intake: when a follow-up step fails after the lead is saved, the lead is flagged Needs Review for staff and the inquiry is kept", async () => {
  const state: { review_status: string; review_reason: string | null; events: Row[] } = { review_status: "none", review_reason: null, events: [] };
  const result = (data: unknown, error: unknown = null) => ({ data, error });
  const proj = () => ({ review_status: state.review_status, review_reason: state.review_reason, contact_id: "c1", stage: "new", contacts: { first_name: "Ann", email: null } });
  const from = (table: string) => {
    let patch: Row | null = null;
    const b: any = {
      select: () => b, eq: () => b, order: () => b, limit: () => b,
      update: (p: Row) => ((patch = p), b),
      insert: async (r: Row) => (table === "events" && state.events.push(r), result(null)),
      maybeSingle: async () => result(null),
      single: async () => result(table === "projects" ? proj() : null),
      then: (res: any) => {
        if (table === "projects" && patch) {
          if ("project_type" in patch) return Promise.resolve(result(null, { message: "columns failed" })).then(res); // step 1 fails
          Object.assign(state, patch);
        }
        return Promise.resolve(result(null)).then(res);
      },
    };
    return b;
  };
  const rpc = async (name: string) =>
    name === "submit_website_inquiry" ? result({ project_id: "p1", outcome: "created" }) : name === "record_lead_assessment" ? result(null, { message: "assessment failed" }) : result({ estimate_id: "e1" });
  const db = { from, rpc } as unknown as Parameters<typeof processInquiry>[1];
  delete process.env.EMAIL_SENDING_ENABLED;
  const q = { submission_key: "k", first_name: "Ann", last_name: null, email: "ann@example.com", phone: null, city: null, postal_code: null, project_type: "new_installation", material: "hardwood", square_footage: 500, timeline: "1_3_months", rooms: null, species: null, pattern: null, finish: null, preferred_contact: null, notes: null } as unknown as Parameters<typeof processInquiry>[0];
  const quiet = console.error;
  console.error = () => {};
  let r;
  try {
    r = await processInquiry(q, db);
  } finally {
    console.error = quiet;
  }
  assert.equal(r.project_id, "p1", "the lead is kept and returned");
  assert.equal(r.fully_processed, false);
  assert.equal(state.review_status, "needs_review");
  assert.match(state.review_reason ?? "", /project columns, lead assessment/);
});

test("duplicate website submissions return success without processing again (and never email twice)", () => {
  const p = readFileSync(new URL("./leads/process.ts", import.meta.url), "utf8");
  assert.match(p, /outcome === "duplicate"\)\s*\n?\s*return/);
  const send = readFileSync(new URL("./leads/estimate-send.ts", import.meta.url), "utf8");
  assert.match(send, /estimate-email:\$\{e\.id\}:1/);
  assert.match(send, /inquiry-ack:\$\{projectId\}/);
});
