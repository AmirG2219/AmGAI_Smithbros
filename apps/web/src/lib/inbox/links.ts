import type { SupabaseClient } from "@supabase/supabase-js";

// How Inbox mail is tied to Contacts and projects, through its conversation.
//
// Contact: the sender's address matched a client's address exactly (done when the mail arrives, or when staff press "Create contact").
//
// Project: an email does not say which project it is about, so it is never guessed from the sender, not even for a customer with
// only one project. A conversation has a project only when our own email started it (an estimate, a contract) or staff linked it
// with "Link to project". Those links are deliberate, so they count. (Before 2026-11-28 the old inbox table could hold guessed
// links; the merge into conversations did not carry any project links over.)
export const explicitProjectId = (email: { project_id?: string | null }): string | null => email.project_id ?? null;

export type ConversationSummary = {
  key: string;
  emailId: string; // the newest message: opens the conversation in the Inbox (/inbox?e=<id>)
  subject: string;
  messages: number;
  lastAt: string;
  lastDirection: "inbound" | "outbound";
  needsAttention: boolean; // newest message is from the customer and still open
  href: string;
};

type MailRow = { id: string; direction: "inbound" | "outbound"; subject: string; occurred_at: string; conversation_id: string; status: string };

// Groups messages by their conversation. Each message counts once.
export function groupConversations(rows: MailRow[]): ConversationSummary[] {
  const seen = new Set<string>();
  const groups = new Map<string, MailRow[]>();
  for (const r of rows) {
    if (seen.has(r.id)) continue;
    seen.add(r.id);
    const key = r.conversation_id;
    groups.set(key, [...(groups.get(key) ?? []), r]);
  }
  return [...groups.entries()]
    .map(([key, msgs]) => {
      const sorted = [...msgs].sort((a, b) => b.occurred_at.localeCompare(a.occurred_at));
      const last = sorted[0];
      return {
        key,
        emailId: last.id,
        subject: last.subject || "(no subject)",
        messages: sorted.length,
        lastAt: last.occurred_at,
        lastDirection: last.direction,
        needsAttention: last.direction === "inbound" && last.status === "open",
        href: `/inbox?e=${last.id}`,
      };
    })
    .sort((a, b) => b.lastAt.localeCompare(a.lastAt));
}

// Conversations tied to a contact. `db` must be the signed-in user's client so row security limits this to active admins.
export async function loadContactConversations(db: SupabaseClient, contactId: string, limit = 100): Promise<ConversationSummary[]> {
  const { data } = await db
    .from("mail_messages")
    .select("id, direction, subject, occurred_at, conversation_id, status")
    .eq("contact_id", contactId)
    .order("occurred_at", { ascending: false })
    .limit(limit);
  return groupConversations((data ?? []) as MailRow[]);
}
