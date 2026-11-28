import type { SupabaseClient } from "@supabase/supabase-js";
import { location, type Company } from "@/lib/company";

// Marketing consent on the website form (decision Q5). Canada's anti-spam law (CASL) needs proof of express consent:
// what the person was asked, when, and how. The box is unticked by default; nothing is recorded unless they tick it.
// The wording comes from here, so what we store is exactly what the visitor was shown.

export const CONSENT_VERSION = "website-marketing-v1";

export function marketingConsentText(co: Company): string {
  const where = location(co);
  return `Yes, send me occasional tips and offers by email from ${co.name}${where ? `, ${where}` : ""}. I can unsubscribe at any time.`;
}

// Records consent for a new website lead who ticked the box. Append-only history: it never overwrites earlier events.
export async function recordMarketingConsent(
  db: SupabaseClient,
  a: { contactId: string; email: string; wording: string; submissionKey: string; ip: string | null; userAgent: string | null },
) {
  const { error } = await db.from("consent_events").insert({
    contact_id: a.contactId,
    channel: "email",
    address_normalized: a.email.trim().toLowerCase(),
    event_type: "granted",
    legal_basis: "express",
    purpose: "marketing",
    source: "website estimate form",
    occurred_at: new Date().toISOString(),
    evidence: {
      wording: a.wording,
      wording_version: CONSENT_VERSION,
      checkbox: "unticked by default; ticked by the visitor",
      submission_key: a.submissionKey,
      ip: a.ip,
      user_agent: a.userAgent?.slice(0, 300) ?? null,
    },
  });
  if (error) throw error;
}
