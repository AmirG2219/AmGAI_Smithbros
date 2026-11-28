import { createHash, randomBytes, randomUUID } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import { getCompany } from "@/lib/company";
import { sendRecordedEmail } from "@/lib/email/record";
import { replyToAddress } from "@/lib/email/reply-to";
import { emailEnabled, sendEmail } from "@/lib/email/resend";
import { plainEmail } from "@/lib/email/templates";
import { syncWonFromContract } from "./project-stage";
import { appendSignaturePage } from "./signature-page";
import { DOC_NAME, type DocType } from "./vars";

// Online signing (decision Q2). Each agreement email carries a private link per document. The link's secret is only
// ever in the email: the database keeps its SHA-256, so a database read cannot be turned into a signing link.
// Signing records the typed name, time, IP address and browser, and the fingerprint of the exact PDF shown; a
// record page is added to that PDF, it is stored, and the agreement becomes "signed". Paper copies keep the old path.

export const LINK_DAYS = 30;
export const CONSENT_TEXT =
  "By typing my name and selecting Sign, I confirm that I have read this document, I agree to its terms, and I agree to sign it electronically. I understand my electronic signature is as binding as a handwritten one.";
const SIGNABLE = ["generated", "sent", "returned"];

const sha256 = (b: Uint8Array | string) => createHash("sha256").update(b).digest("hex");
const appUrl = () => (process.env.APP_URL ?? "http://localhost:3000").replace(/\/$/, "");
export const tokenOk = (t: string) => /^[A-Za-z0-9_-]{43}$/.test(t);

// One link per document in an email. Returns the links to put in it.
export async function createSignatureRequests(
  db: SupabaseClient,
  createdBy: string,
  recipient: string,
  docs: { agreementId: string; documentId: string; sha256: string; label: string }[],
): Promise<{ label: string; url: string }[]> {
  const out: { label: string; url: string }[] = [];
  const expires = new Date(Date.now() + LINK_DAYS * 86_400_000).toISOString();
  for (const d of docs) {
    const token = randomBytes(32).toString("base64url");
    const { error } = await db.from("signature_requests").insert({
      agreement_id: d.agreementId,
      document_id: d.documentId,
      document_sha256: d.sha256,
      token_hash: sha256(token),
      recipient_email: recipient.trim().toLowerCase(),
      created_by: createdBy,
      expires_at: expires,
    });
    if (error) throw error;
    out.push({ label: d.label, url: `${appUrl()}/sign/${token}` });
  }
  return out;
}

export type SigningView =
  | { state: "invalid" }
  | { state: "expired" }
  | { state: "closed"; documentName: string } // the agreement was revised or cancelled after the link went out
  | { state: "signed"; documentName: string; signerName: string; signedAt: string }
  | { state: "open"; requestId: string; documentName: string; customerName: string; email: string };

type Loaded = {
  id: string;
  agreement_id: string;
  document_id: string;
  document_sha256: string;
  recipient_email: string;
  expires_at: string;
  viewed_at: string | null;
  signed_at: string | null;
  signer_name: string | null;
  signed_document_id: string | null;
  agreements: { id: string; status: string; document_type: DocType; project_id: string; projects: { contact_id: string; contacts: { first_name: string; last_name: string | null } | null } | null } | null;
  agreement_documents: { storage_path: string; sha256: string } | null;
};

const one = <T,>(v: T | T[] | null): T | null => (Array.isArray(v) ? (v[0] ?? null) : v);

async function load(db: SupabaseClient, token: string): Promise<Loaded | null> {
  if (!tokenOk(token)) return null;
  const { data } = await db
    .from("signature_requests")
    .select(
      "id, agreement_id, document_id, document_sha256, recipient_email, expires_at, viewed_at, signed_at, signer_name, signed_document_id, agreements(id, status, document_type, project_id, projects(contact_id, contacts(first_name, last_name))), agreement_documents!signature_requests_document_id_fkey(storage_path, sha256)",
    )
    .eq("token_hash", sha256(token))
    .maybeSingle();
  if (!data) return null;
  const r = data as unknown as Loaded;
  const a = one(r.agreements as unknown as Loaded["agreements"][]) ?? r.agreements;
  const p = a ? (one(a.projects as unknown as NonNullable<Loaded["agreements"]>["projects"][]) ?? a.projects) : null;
  const c = p ? (one(p.contacts as unknown as { first_name: string; last_name: string | null }[]) ?? p.contacts) : null;
  return { ...r, agreements: a ? { ...a, projects: p ? { ...p, contacts: c } : null } : null, agreement_documents: one(r.agreement_documents as unknown as Loaded["agreement_documents"][]) ?? r.agreement_documents };
}

function viewOf(r: Loaded | null): SigningView {
  if (!r?.agreements || !r.agreement_documents) return { state: "invalid" };
  const documentName = DOC_NAME[r.agreements.document_type] ?? "Agreement";
  if (r.signed_at && r.signed_document_id)
    return { state: "signed", documentName, signerName: r.signer_name ?? "", signedAt: r.signed_at };
  if (!r.signed_at && new Date(r.expires_at).getTime() < Date.now()) return { state: "expired" };
  if (!r.signed_at && !SIGNABLE.includes(r.agreements.status)) return { state: "closed", documentName };
  const c = r.agreements.projects?.contacts;
  return { state: "open", requestId: r.id, documentName, customerName: [c?.first_name, c?.last_name].filter(Boolean).join(" "), email: r.recipient_email };
}

// What the signing page shows. Opening the page is recorded once.
export async function openSigning(db: SupabaseClient, token: string): Promise<SigningView> {
  const r = await load(db, token);
  const v = viewOf(r);
  if (v.state === "open" && r && !r.viewed_at)
    await db.from("signature_requests").update({ viewed_at: new Date().toISOString() }).eq("id", r.id).is("viewed_at", null);
  return v;
}

// The PDF behind a link: the signed copy once signed, otherwise the document to review. Null when the link is not usable.
export async function signingPdf(db: SupabaseClient, token: string): Promise<Uint8Array | null> {
  const r = await load(db, token);
  const v = viewOf(r);
  if (!r || v.state === "invalid" || v.state === "expired" || v.state === "closed") return null;
  let path = r.agreement_documents!.storage_path;
  if (v.state === "signed") {
    const { data } = await db.from("agreement_documents").select("storage_path").eq("id", r.signed_document_id!).maybeSingle();
    if (!data) return null;
    path = data.storage_path as string;
  }
  const file = await db.storage.from("agreements").download(path);
  return file.error || !file.data ? null : new Uint8Array(await file.data.arrayBuffer());
}

export type SignResult = { ok: true } | { ok: false; error: string };

// Signs. Safe to repeat: if a previous attempt recorded the signature but stopped before finishing (storing the signed
// PDF, updating the agreement), calling again completes it without signing twice.
export async function sign(db: SupabaseClient, token: string, input: { name: string; agree: boolean; ip: string | null; userAgent: string | null }): Promise<SignResult> {
  const name = input.name.replace(/\s+/g, " ").trim().slice(0, 120);
  let r = await load(db, token);
  const v = viewOf(r);
  if (v.state === "signed") return { ok: true };
  if (v.state === "invalid") return { ok: false, error: "This signing link is not valid." };
  if (v.state === "expired") return { ok: false, error: "This signing link has expired. Please ask us for a new one." };
  if (v.state === "closed") return { ok: false, error: "This document has been replaced or withdrawn, so it can no longer be signed. Please check your email for a newer version." };
  if (!r!.signed_at) {
    if (name.length < 2) return { ok: false, error: "Type your full name to sign." };
    if (!input.agree) return { ok: false, error: "Tick the box to confirm you agree to sign electronically." };
  }

  // The file must still be exactly the one the link was made for.
  const original = await db.storage.from("agreements").download(r!.agreement_documents!.storage_path);
  if (original.error || !original.data) return { ok: false, error: "The document could not be loaded. Please try again shortly." };
  const bytes = new Uint8Array(await original.data.arrayBuffer());
  if (sha256(bytes) !== r!.document_sha256) {
    console.error(`[signing] document ${r!.document_id} does not match its recorded fingerprint; refusing to sign`);
    return { ok: false, error: "This document could not be verified, so it cannot be signed. Please contact us." };
  }

  // 1. The signature itself, recorded once (the database refuses a second one and anything after expiry).
  if (!r!.signed_at) {
    const signedAt = new Date().toISOString();
    const up = await db
      .from("signature_requests")
      .update({ signed_at: signedAt, signer_name: name, signer_ip: input.ip?.slice(0, 64) ?? null, signer_user_agent: input.userAgent?.slice(0, 400) ?? null, consent_text: CONSENT_TEXT })
      .eq("id", r!.id)
      .is("signed_at", null)
      .select("id");
    if (up.error) return { ok: false, error: "Signing did not go through. Please try again." };
    r = await load(db, token); // whichever attempt recorded it first, continue from what is stored
    if (!r?.signed_at) return { ok: false, error: "Signing did not go through. Please try again." };
  }

  return finish(db, r!, bytes);
}

async function finish(db: SupabaseClient, r: Loaded, original: Uint8Array): Promise<SignResult> {
  const a = r.agreements!;
  const ctx = { projectId: a.project_id, contactId: a.projects!.contact_id };
  const co = await getCompany(db);
  const documentName = DOC_NAME[a.document_type] ?? "Agreement";
  const { data: full } = await db.from("signature_requests").select("signer_ip, signer_user_agent").eq("id", r.id).single();

  // 2. The signed PDF: the original pages plus the signature record, stored as its own document.
  const signed = await appendSignaturePage(original, {
    documentName,
    companyName: co.name,
    signerName: r.signer_name!,
    signerEmail: r.recipient_email,
    signedAt: new Date(r.signed_at!),
    ip: (full?.signer_ip as string | null) ?? null,
    userAgent: (full?.signer_user_agent as string | null) ?? null,
    originalSha256: r.document_sha256,
    requestId: r.id,
    consentText: CONSENT_TEXT,
  });
  const { data: prev } = await db.from("agreement_documents").select("revision_number").eq("agreement_id", a.id).eq("document_kind", "signed_online");
  const revision = Math.max(0, ...((prev ?? []) as { revision_number: number }[]).map((d) => d.revision_number)) + 1;
  const path = `${a.project_id}/${a.id}/signed-online-r${revision}-${randomUUID().slice(0, 8)}.pdf`;
  const up = await db.storage.from("agreements").upload(path, signed, { contentType: "application/pdf", upsert: false });
  if (up.error) return { ok: false, error: "Your signature is recorded, but the signed copy could not be saved yet. Please try again in a moment." };
  const doc = await db
    .from("agreement_documents")
    .insert({ agreement_id: a.id, document_kind: "signed_online", revision_number: revision, storage_path: path, sha256: sha256(signed), mime_type: "application/pdf", size_bytes: signed.byteLength, signed_at: r.signed_at })
    .select("id")
    .single();
  if (doc.error) {
    await db.storage.from("agreements").remove([path]).catch(() => undefined);
    console.error("[signing] signed document not recorded:", doc.error.message);
    return { ok: false, error: "Your signature is recorded, but the signed copy could not be saved yet. Please try again in a moment." };
  }
  await db.from("signature_requests").update({ signed_document_id: doc.data.id }).eq("id", r.id).is("signed_document_id", null);

  // 3. The agreement is signed; a signed work contract wins the project.
  const st = await db.from("agreements").update({ status: "signed" }).eq("id", a.id).in("status", SIGNABLE);
  if (st.error) console.error("[signing] agreement status not updated:", st.error.message);
  await db.from("events").insert({
    contact_id: ctx.contactId,
    project_id: ctx.projectId,
    event_type: "agreement.signed_online",
    summary: `${r.signer_name} signed the ${documentName} online`,
    details: { agreement_id: a.id, signature_request_id: r.id },
    actor_user_id: null,
    source: "customer",
  });
  if (a.document_type === "work_contract")
    try {
      await syncWonFromContract(db, ctx, null);
    } catch (e) {
      console.error("[signing] project stage not updated:", e);
    }

  // 4. Copies: the customer gets the signed PDF; the team gets a heads-up. Failures here never undo the signature.
  try {
    await sendRecordedEmail({
      db,
      contactId: ctx.contactId,
      projectId: ctx.projectId,
      to: r.recipient_email,
      mail: plainEmail(co, {
        subject: `Your signed ${documentName}`,
        body: `Hi ${a.projects?.contacts?.first_name ?? "there"},\n\nThank you for signing your ${documentName}. Your signed copy is attached for your records.\n\nWe'll be in touch about the next steps.`,
        signature: co.name,
      }),
      idempotencyKey: `signed-copy:${r.id}`,
      replyTo: replyToAddress(),
      attachments: [{ filename: `${documentName.replace(/[^\w]+/g, "-")}-signed.pdf`, content: Buffer.from(signed), contentType: "application/pdf" }],
    });
  } catch (e) {
    console.error("[signing] customer copy not sent:", e);
  }
  const team = (process.env.ALERT_EMAILS ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  if (team.length && emailEnabled()) {
    const mail = plainEmail(co, {
      subject: `Signed: ${r.signer_name} signed the ${documentName}`,
      body: `${r.signer_name} signed the ${documentName} online. The signed copy is attached and saved with the agreement.\n\nOpen it in the dashboard: ${appUrl()}/agreements/${a.id}`,
      signature: co.name,
    });
    const sent = await sendEmail({ to: team, ...mail, idempotencyKey: `signed-alert:${r.id}`, attachments: [{ filename: `${documentName.replace(/[^\w]+/g, "-")}-signed.pdf`, content: Buffer.from(signed), contentType: "application/pdf" }] });
    if (!sent.ok) console.error(`[signing] team alert not sent (${sent.code})`);
  }
  return { ok: true };
}
