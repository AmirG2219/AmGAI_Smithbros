import type { SupabaseClient } from "@supabase/supabase-js";
import { replyAiEnabled } from "./draft";
import { createOrRefreshDraft } from "./drafts";
import { analyzeStoredEmail } from "./inbound";
import { notifyOwnerOfDrafts } from "./notify-owner";

// What happens when a new email arrives (decision AI-3): sort it, write the reply draft straight away (no one has to
// open it first), then tell the owner. Runs after the webhook has answered, so a slow AI never delays n8n.
export async function handleArrival(db: SupabaseClient, emailId: string) {
  const triage = await analyzeStoredEmail(db, emailId);
  if (!replyAiEnabled()) return; // without an AI key there is nothing worth drafting ahead
  // Draft when a reply is expected. If sorting failed (null), draft anyway: missing a customer is worse than a spare draft.
  if (triage && (!triage.needs_reply || triage.category === "spam_or_marketing")) return;

  try {
    const { data: existing } = await db.from("email_drafts").select("id").eq("message_id", emailId).limit(1);
    if (!existing?.length) await createOrRefreshDraft(db, emailId);
  } catch (e) {
    console.error("[assistant] draft on arrival failed:", e);
    return;
  }

  try {
    await notifyOwnerOfDrafts(db);
  } catch (e) {
    console.error("[assistant] owner notice failed:", e);
  }
}
