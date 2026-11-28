import { createHash } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import { getCompany } from "@/lib/company";
import { emailEnabled, sendEmail } from "@/lib/email/resend";
import { ownerDraftsEmail, type DraftNotice } from "@/lib/email/templates";

// Tells the owner, by email, that AI replies to leads and customers are waiting for approval (decision AI-3).
// - Only mail from a known customer, or that the AI sorted as a lead, customer, scheduling or quote/contract email.
// - Bundled: after a notice, the next one waits QUIET_MINUTES so a busy hour is one or two emails, not a buzz per message.
//   Drafts held back are picked up by the next arrival or by the scheduled sweep (/api/automation/draft-notices).
// - Each draft is announced once (email_drafts.notified_at). Recipients: ALERT_EMAILS, like the new-lead alert.

export const QUIET_MINUTES = 5;
const WINDOW_HOURS = 24; // older unannounced drafts are no longer news
const CUSTOMER_CATEGORIES = new Set(["lead_reply", "customer_question", "scheduling", "quote_or_contract"]);

type Pending = {
  id: string;
  body_text: string;
  created_at: string;
  messages: {
    id: string;
    from_name: string | null;
    from_address: string;
    subject: string;
    summary: string | null;
    category: string | null;
    conversations: { contact_id: string | null } | { contact_id: string | null }[] | null;
  } | null;
};

const one = <T,>(v: T | T[] | null | undefined): T | null => (Array.isArray(v) ? (v[0] ?? null) : (v ?? null));
const appUrl = () => (process.env.APP_URL ?? "http://localhost:3000").replace(/\/$/, "");

export function isForOwner(m: { category: string | null; contactId: string | null }) {
  return !!m.contactId || (m.category !== null && CUSTOMER_CATEGORIES.has(m.category));
}

export async function notifyOwnerOfDrafts(db: SupabaseClient, now = new Date()): Promise<{ sent: number; reason?: string }> {
  const to = (process.env.ALERT_EMAILS ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  if (!to.length) return { sent: 0, reason: "ALERT_EMAILS is not set" };
  if (!emailEnabled()) return { sent: 0, reason: "email sending is off" };

  const { data: last } = await db.from("email_drafts").select("notified_at").not("notified_at", "is", null).order("notified_at", { ascending: false }).limit(1);
  const lastAt = last?.[0]?.notified_at ? new Date(last[0].notified_at as string) : null;
  if (lastAt && now.getTime() - lastAt.getTime() < QUIET_MINUTES * 60_000) return { sent: 0, reason: "bundling: a notice went out recently" };

  const since = new Date(now.getTime() - WINDOW_HOURS * 3_600_000).toISOString();
  const { data, error } = await db
    .from("email_drafts")
    .select("id, body_text, created_at, messages(id, from_name, from_address, subject, summary, category, conversations(contact_id))")
    .is("notified_at", null)
    .eq("status", "draft")
    .eq("source", "ai")
    .gte("created_at", since)
    .order("created_at", { ascending: true })
    .limit(20);
  if (error) throw error;

  const due = ((data ?? []) as unknown as Pending[]).filter((d) => {
    const m = d.messages;
    return m && isForOwner({ category: m.category, contactId: one(m.conversations)?.contact_id ?? null });
  });
  if (!due.length) return { sent: 0, reason: "nothing waiting" };

  const items: DraftNotice[] = due.map((d) => {
    const m = d.messages!;
    return {
      who: m.from_name || m.from_address,
      about: m.summary || m.subject || "(no subject)",
      preview: d.body_text.replace(/\s+/g, " ").trim().slice(0, 160) + (d.body_text.length > 160 ? "…" : ""),
      url: `${appUrl()}/inbox?e=${m.id}`,
    };
  });
  const mail = ownerDraftsEmail(await getCompany(db), items, `${appUrl()}/inbox`);
  const ids = due.map((d) => d.id);
  const r = await sendEmail({ to, ...mail, idempotencyKey: `owner-drafts:${createHash("sha256").update(ids.join(",")).digest("hex")}` });
  if (!r.ok) {
    console.error(`[assistant] owner notice failed (${r.code}): ${r.summary}`);
    return { sent: 0, reason: "the email could not be sent" };
  }
  await db.from("email_drafts").update({ notified_at: now.toISOString() }).in("id", ids).is("notified_at", null);
  return { sent: ids.length };
}
