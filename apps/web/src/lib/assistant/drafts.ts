import { explicitProjectId } from "@/lib/inbox/links";
import type { SupabaseClient } from "@supabase/supabase-js";
import { loadLeadForEmail } from "@/lib/leads/email-context";
import { leadFacts } from "@/lib/leads/email-draft";
import { allChecks, draftReply, lintDraft, replyAiEnabled, type ThreadMessage } from "./draft";
import { getCompany } from "@/lib/company";
import { loadKnowledge } from "./knowledge";
import { loadLearning } from "./learning";
import { LOCALE, TZ } from "@/lib/region";

type EmailRow = {
  id: string;
  from_address: string;
  from_name: string | null;
  subject: string;
  body_text: string;
  conversation_id: string;
  occurred_at: string;
  contact_id: string | null;
  project_id: string | null;
  direction: "inbound" | "outbound";
};

const COLUMNS = "id, from_address, from_name, subject, body_text, conversation_id, occurred_at, contact_id, project_id, direction";

const rePrefix = (s: string) => (/^re:/i.test(s) ? s : `Re: ${s || "your email"}`);
const firstName = (e: EmailRow) => (e.from_name ?? e.from_address.split("@")[0]).split(/\s+/)[0].replace(/[^\p{L}'-]/gu, "") || "there";

export async function loadThread(db: SupabaseClient, email: EmailRow): Promise<EmailRow[]> {
  // The latest 30 messages of the conversation, oldest first.
  const { data } = await db
    .from("mail_messages")
    .select(COLUMNS)
    .eq("conversation_id", email.conversation_id)
    .order("occurred_at", { ascending: false })
    .limit(30);
  if (data) data.reverse();
  return (data as EmailRow[] | null)?.length ? (data as EmailRow[]) : [email];
}

// Writes (or rewrites) the one open draft for an inbound email. With an OpenAI key the draft is grounded in our
// records and the owner's standard answers; without one it is a blank reply for the owner to write.
export async function createOrRefreshDraft(db: SupabaseClient, emailId: string, instruction?: string, opts?: { blank?: boolean }) {
  const useAi = replyAiEnabled() && !opts?.blank;
  const { data: email } = await db.from("mail_messages").select(COLUMNS).eq("id", emailId).single();
  if (!email) throw new Error("Email not found");
  const e = email as EmailRow;
  if (e.direction !== "inbound") throw new Error("Only inbound emails can be replied to");

  const thread = await loadThread(db, e);
  const projectId = explicitProjectId(e);
  const lead = projectId ? await loadLeadForEmail(db, projectId) : null;
  const facts = lead ? leadFacts(lead.ctx) : null;
  const knowledge = await loadKnowledge(db);
  const learning = useAi ? await loadLearning(db) : undefined;

  let subject = rePrefix(e.subject);
  let body = `Hi ${firstName(e)},\n\nThanks for getting in touch.\n\n`;
  let checks: string[] = [];
  let source: "ai" | "manual" = "manual";
  let model: string | null = null;
  let aiBody: string | null = null;

  if (useAi) {
    const messages: ThreadMessage[] = thread.map((m) => ({
      direction: m.direction,
      who: m.from_name ?? m.from_address,
      date: new Date(m.occurred_at).toLocaleString(LOCALE, { timeZone: TZ, dateStyle: "medium", timeStyle: "short" }),
      text: m.body_text,
    }));
    const d = await draftReply({
      company: await getCompany(db),
      originalSubject: e.subject,
      thread: messages,
      facts,
      knowledge,
      instruction,
      bookingUrl: process.env.CALENDLY_URL || null,
      learning,
    });
    // Everything the draft was allowed to rely on; anything else it states gets flagged.
    const sources = [
      ...thread.map((m) => m.body_text),
      facts ?? "",
      ...knowledge.faqs.map((f) => `${f.title ?? ""} ${f.content}`),
      ...knowledge.rules,
      instruction ?? "",
      process.env.CALENDLY_URL ?? "",
    ].join("\n");
    subject = d.subject;
    body = d.body;
    aiBody = d.body;
    checks = allChecks(d.needsInput, lintDraft(d.body, sources));
    source = "ai";
    model = d.model;
  }

  const fields = { subject, body_text: body, ai_body_text: aiBody, checks, source, model, status: "draft", approved_by: null, approved_at: null, error_summary: null };
  const { data: open } = await db.from("email_drafts").select("id").eq("message_id", emailId).in("status", ["draft", "approved", "failed"]).maybeSingle();
  if (open) {
    const { error } = await db.from("email_drafts").update(fields).eq("id", open.id);
    if (error) throw error;
    return { draftId: open.id as string, source };
  }
  const { data: created, error } = await db.from("email_drafts").insert({ message_id: emailId, ...fields }).select("id").single();
  if (error) throw error;
  return { draftId: created.id as string, source };
}
