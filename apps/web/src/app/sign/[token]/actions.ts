"use server";

import { headers } from "next/headers";
import { sign, tokenOk } from "@/lib/agreements/signing";
import { createAdminClient } from "@/lib/supabase/admin";

// The customer's signature. No login: the private link is the permission, and lib/agreements/signing.ts checks it,
// the document's fingerprint, expiry and the agreement's status before anything is recorded.
export async function signAction(token: string, name: string, agree: boolean): Promise<{ ok: boolean; error?: string }> {
  if (!tokenOk(token)) return { ok: false, error: "This signing link is not valid." };
  const h = await headers();
  const ip = (h.get("x-forwarded-for") ?? "").split(",")[0].trim() || h.get("x-real-ip") || null;
  return sign(createAdminClient(), token, { name: String(name ?? ""), agree: agree === true, ip, userAgent: h.get("user-agent") });
}
