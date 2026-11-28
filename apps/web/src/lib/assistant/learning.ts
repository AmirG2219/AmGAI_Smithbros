import type { SupabaseClient } from "@supabase/supabase-js";

export type Lesson = { ai: string; final: string; sentAt: string };

export type Learning = {
  lessons: Lesson[]; // drafts the owner changed before sending: the assistant's wording and what they actually sent
  ownerWritten: string[]; // replies the owner wrote entirely by hand
  stats: { sent: number; edited: number };
};

const norm = (s: string) => s.replace(/\s+/g, " ").trim();
const clip = (s: string, n: number) => (s.length > n ? s.slice(0, n) + "…" : s);

// How well the AI is doing (decision AI-6): of the AI drafts sent in the last `days`, how many went out exactly as
// written. The same comparison that drives learning; rising over time means the owner trusts the drafts more.
export async function draftQuality(db: SupabaseClient, days = 30): Promise<{ sent: number; unchanged: number }> {
  const since = new Date(Date.now() - days * 86_400_000).toISOString();
  const { data } = await db.from("email_drafts").select("ai_body_text, body_text").eq("status", "sent").eq("source", "ai").gte("sent_at", since).limit(1000);
  const rows = (data ?? []) as { ai_body_text: string | null; body_text: string }[];
  return { sent: rows.length, unchanged: rows.filter((r) => r.ai_body_text !== null && norm(r.ai_body_text) === norm(r.body_text)).length };
}

// Learning needs no extra storage: every draft already keeps the assistant's original text next to what was sent.
export async function loadLearning(db: SupabaseClient, maxLessons = 5): Promise<Learning> {
  const { data } = await db
    .from("email_drafts")
    .select("source, ai_body_text, body_text, sent_at")
    .eq("status", "sent")
    .order("sent_at", { ascending: false })
    .limit(30);
  const rows = (data ?? []) as { source: string; ai_body_text: string | null; body_text: string; sent_at: string }[];

  const edited = rows.filter((r) => r.source === "ai" && r.ai_body_text && norm(r.ai_body_text) !== norm(r.body_text));
  return {
    lessons: edited.slice(0, maxLessons).map((r) => ({ ai: clip(r.ai_body_text!, 1200), final: clip(r.body_text, 1200), sentAt: r.sent_at })),
    ownerWritten: rows.filter((r) => r.source === "manual").slice(0, 3).map((r) => clip(r.body_text, 800)),
    stats: { sent: rows.length, edited: edited.length },
  };
}
