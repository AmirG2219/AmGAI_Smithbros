import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { PDFDocument } from "pdf-lib";
import type { SupabaseClient } from "@supabase/supabase-js";
import { appendSignaturePage } from "./signature-page";
import { CONSENT_TEXT, createSignatureRequests, openSigning, sign, signingPdf } from "./signing";

// Online signing (decision Q2), against an in-memory database and file store. No network, no real email.

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>;
const sha = (b: Uint8Array | string) => createHash("sha256").update(b).digest("hex");

async function samplePdf(text = "Work contract") {
  const pdf = await PDFDocument.create();
  pdf.addPage([612, 792]).drawText(text, { x: 50, y: 700 });
  return pdf.save();
}

function fakeDb(t: Record<string, Row[]>, files: Map<string, Uint8Array>) {
  let n = 0;
  const from = (table: string) => {
    const filters: ((r: Row) => boolean)[] = [];
    let op: "select" | "update" | "insert" = "select";
    let patch: Row = {};
    let ins: Row[] = [];
    const b: any = {
      select: () => b,
      eq: (k: string, v: unknown) => (filters.push((r) => r[k] === v), b),
      is: (k: string, v: unknown) => (filters.push((r) => (r[k] ?? null) === v), b),
      in: (k: string, v: unknown[]) => (filters.push((r) => v.includes(r[k])), b),
      neq: (k: string, v: unknown) => (filters.push((r) => r[k] !== v), b),
      order: () => b,
      limit: () => b,
      update: (p: Row) => ((op = "update"), (patch = p), b),
      insert: (r: Row | Row[]) => ((op = "insert"), (ins = Array.isArray(r) ? r : [r]), b),
      maybeSingle: () => run().then((r) => ({ data: r.data?.[0] ?? null, error: r.error ?? null })),
      single: () => run().then((r) => ({ data: r.data?.[0] ?? null, error: r.error ?? null })),
      then: (res: any, rej: any) => run().then(res, rej),
    };
    async function run(): Promise<{ data?: Row[]; error?: { message: string } }> {
      t[table] ??= [];
      if (op === "insert") {
        const made = ins.map((r) => ({ id: `${table}-${++n}`, created_at: new Date().toISOString(), ...r }));
        t[table].push(...made);
        return { data: made };
      }
      const hit = t[table].filter((r) => filters.every((f) => f(r)));
      if (op === "update") {
        for (const r of hit) Object.assign(r, patch);
        return { data: hit };
      }
      if (table === "signature_requests")
        return {
          data: hit.map((r) => {
            const a = t.agreements.find((x) => x.id === r.agreement_id);
            const p = a && t.projects.find((x) => x.id === a.project_id);
            const c = p && t.contacts.find((x) => x.id === p.contact_id);
            return { ...r, agreements: a ? { ...a, projects: p ? { ...p, contacts: c ?? null } : null } : null, agreement_documents: t.agreement_documents.find((d) => d.id === r.document_id) ?? null };
          }),
        };
      return { data: hit };
    }
    return b;
  };
  const storage = {
    from: () => ({
      download: async (path: string) => (files.has(path) ? { data: new Blob([Buffer.from(files.get(path)!)]), error: null } : { data: null, error: { message: "missing" } }),
      upload: async (path: string, body: Uint8Array) => (files.set(path, body), { error: null }),
      remove: async (paths: string[]) => (paths.forEach((p) => files.delete(p)), { error: null }),
    }),
  };
  return { from, storage } as unknown as SupabaseClient;
}

const saved = { ...process.env };
beforeEach(() => {
  process.env.APP_URL = "https://app.example";
  delete process.env.ALERT_EMAILS;
});
afterEach(() => {
  process.env = { ...saved };
});

async function setup(over: Partial<{ status: string; type: string }> = {}) {
  const original = await samplePdf();
  const files = new Map<string, Uint8Array>([["p1/a1/generated.pdf", original]]);
  const t: Record<string, Row[]> = {
    contacts: [{ id: "c1", first_name: "Ann", last_name: "Lee" }],
    projects: [{ id: "p1", contact_id: "c1", stage: "agreement_sent" }],
    agreements: [{ id: "a1", project_id: "p1", document_type: over.type ?? "work_contract", status: over.status ?? "sent" }],
    agreement_documents: [{ id: "d1", agreement_id: "a1", document_kind: "generated", storage_path: "p1/a1/generated.pdf", sha256: sha(original), revision_number: 1 }],
    signature_requests: [],
    events: [],
    settings: [],
  };
  const db = fakeDb(t, files);
  const [link] = await createSignatureRequests(db, "u-owner", " Ann@Example.com ", [{ agreementId: "a1", documentId: "d1", sha256: sha(original), label: "Review and sign the work contract" }]);
  const token = link.url.split("/sign/")[1];
  return { t, db, files, token, link, original };
}

test("a signing link carries a long random secret; only its hash is stored", async () => {
  const { t, link, token } = await setup();
  assert.match(link.url, /^https:\/\/app\.example\/sign\/[A-Za-z0-9_-]{43}$/);
  const r = t.signature_requests[0];
  assert.equal(r.token_hash, sha(token));
  assert.ok(!JSON.stringify(r).includes(token), "the secret itself is never stored");
  assert.equal(r.recipient_email, "ann@example.com");
  assert.ok(new Date(r.expires_at).getTime() - Date.now() > 29 * 86_400_000, "valid for about 30 days");
});

test("opening the link shows the document and records the first view; a wrong link shows nothing", async () => {
  const { t, db, token } = await setup();
  const v = await openSigning(db, token);
  assert.equal(v.state, "open");
  assert.ok(t.signature_requests[0].viewed_at);
  assert.deepEqual(await openSigning(db, "x".repeat(43)), { state: "invalid" });
  assert.ok(await signingPdf(db, token), "the document to review is available");
  assert.equal(await signingPdf(db, "x".repeat(43)), null);
});

test("signing records who, when, where and what; stores the PDF with its record page; the agreement is signed and the project won", async () => {
  const { t, db, token, files, original } = await setup();
  const r = await sign(db, token, { name: "  Ann   Lee ", agree: true, ip: "203.0.113.9", userAgent: "TestBrowser/1" });
  assert.deepEqual(r, { ok: true });
  const req = t.signature_requests[0];
  assert.equal(req.signer_name, "Ann Lee");
  assert.equal(req.signer_ip, "203.0.113.9");
  assert.equal(req.consent_text, CONSENT_TEXT);
  const doc = t.agreement_documents.find((d) => d.document_kind === "signed_online")!;
  assert.equal(req.signed_document_id, doc.id);
  assert.equal(doc.uploaded_by, undefined, "nobody uploaded it");
  assert.equal(doc.signed_at, req.signed_at);
  const stored = files.get(doc.storage_path)!;
  assert.equal(doc.sha256, sha(stored));
  assert.equal((await PDFDocument.load(stored)).getPageCount(), (await PDFDocument.load(original)).getPageCount() + 1, "original pages plus the record page");
  assert.equal(t.agreements[0].status, "signed");
  assert.equal(t.projects[0].stage, "won", "a signed work contract wins the project");
  assert.ok(t.events.some((e) => e.event_type === "agreement.signed_online" && e.source === "customer" && e.actor_user_id === null));
  assert.equal((await openSigning(db, token)).state, "signed");
});

test("signing twice signs once", async () => {
  const { t, db, token } = await setup();
  await sign(db, token, { name: "Ann Lee", agree: true, ip: null, userAgent: null });
  assert.deepEqual(await sign(db, token, { name: "Someone Else", agree: true, ip: null, userAgent: null }), { ok: true });
  assert.equal(t.agreement_documents.filter((d) => d.document_kind === "signed_online").length, 1);
  assert.equal(t.signature_requests[0].signer_name, "Ann Lee");
});

test("a name and agreement to sign electronically are both required", async () => {
  const { t, db, token } = await setup();
  assert.equal((await sign(db, token, { name: "A", agree: true, ip: null, userAgent: null })).ok, false);
  assert.equal((await sign(db, token, { name: "Ann Lee", agree: false, ip: null, userAgent: null })).ok, false);
  assert.equal(t.signature_requests[0].signed_at, undefined);
});

test("expired links, replaced agreements and a changed file cannot be signed", async () => {
  const a = await setup();
  a.t.signature_requests[0].expires_at = new Date(Date.now() - 1000).toISOString();
  assert.match((await sign(a.db, a.token, { name: "Ann Lee", agree: true, ip: null, userAgent: null }) as { error: string }).error, /expired/);

  const b = await setup({ status: "superseded" });
  assert.equal((await openSigning(b.db, b.token)).state, "closed");
  assert.match((await sign(b.db, b.token, { name: "Ann Lee", agree: true, ip: null, userAgent: null }) as { error: string }).error, /replaced or withdrawn/);

  const c = await setup();
  c.files.set("p1/a1/generated.pdf", await samplePdf("Work contract, price changed")); // not the file the link was made for
  const r = await sign(c.db, c.token, { name: "Ann Lee", agree: true, ip: null, userAgent: null });
  assert.equal(r.ok, false);
  assert.equal(c.t.signature_requests[0].signed_at, undefined, "nothing recorded");
});

test("an interrupted signing is finished on the next attempt, not signed again", async () => {
  const { t, db, token } = await setup();
  // The signature was recorded, then the process stopped before the signed PDF was stored.
  Object.assign(t.signature_requests[0], { signed_at: new Date().toISOString(), signer_name: "Ann Lee", consent_text: CONSENT_TEXT });
  assert.equal((await openSigning(db, token)).state, "open");
  assert.deepEqual(await sign(db, token, { name: "", agree: false, ip: null, userAgent: null }), { ok: true });
  assert.equal(t.agreements[0].status, "signed");
  assert.equal(t.signature_requests[0].signer_name, "Ann Lee");
});

test("a signed policy alone never wins the project", async () => {
  const { t, db, token } = await setup({ type: "policy_liability" });
  await sign(db, token, { name: "Ann Lee", agree: true, ip: null, userAgent: null });
  assert.equal(t.agreements[0].status, "signed");
  assert.equal(t.projects[0].stage, "agreement_sent");
});

test("the record page renders names outside the basic character set", async () => {
  const out = await appendSignaturePage(await samplePdf(), {
    documentName: "Work Contract", companyName: "Acme", signerName: "Zoë Ångström 李", signerEmail: "z@example.com", signedAt: new Date(),
    ip: null, userAgent: null, originalSha256: "a".repeat(64), requestId: "r1", consentText: CONSENT_TEXT,
  });
  assert.equal((await PDFDocument.load(out)).getPageCount(), 2);
});

test("the agreement email carries the signing buttons; signing pages are public; the database guards the new state", () => {
  const read = (p: string) => readFileSync(new URL(p, import.meta.url), "utf8");
  assert.match(read("./send.ts"), /createSignatureRequests[\s\S]*plainEmail\(co, \{ subject, body, signature: co\.name, actions: signLinks \}\)/);
  assert.match(read("../../proxy.ts"), /path\.startsWith\("\/sign\/"\)/);
  const sql = readFileSync(new URL("../../../../../supabase/migrations/20261128170000_online_signing.sql", import.meta.url), "utf8");
  assert.match(sql, /token_hash text not null unique/);
  assert.match(sql, /signing evidence is write-once/);
  assert.match(sql, /an online-signed document needs a completed online signature/);
  assert.match(sql, /a\.status in \('verified', 'signed'\)/);
});
