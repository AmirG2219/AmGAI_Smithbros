import type { SupabaseClient } from "@supabase/supabase-js";
import { loadLeadForEmail } from "@/lib/leads/email-context";
import { label } from "@/lib/leads/inquiry";
import { leadFacts } from "@/lib/leads/email-draft";
import { isStage, type Situation, type Stage } from "./playbook";

// Where a customer stands with us, for the AI (decision AI-4). Only trusted facts from our own records:
// - the email's conversation is linked to a project (our own email started it, or staff linked it): that project's stage;
// - a known customer without a link: their open projects as background, and the AI asks if it is unclear;
// - an unknown sender: a possible new lead. Nothing is linked automatically.

const CLOSED: Stage[] = ["won", "lost"];

export async function situationFor(
  db: SupabaseClient,
  e: { contact_id: string | null; project_id: string | null },
): Promise<{ situation: Situation; facts: string | null }> {
  if (e.project_id) {
    const lead = await loadLeadForEmail(db, e.project_id);
    if (lead && isStage(lead.ctx.stage)) return { situation: { kind: "project", stage: lead.ctx.stage }, facts: leadFacts(lead.ctx) };
  }
  if (!e.contact_id) return { situation: { kind: "unknown_sender" }, facts: null };

  const [{ data: c }, { data: projects }] = await Promise.all([
    db.from("contacts").select("first_name, last_name").eq("id", e.contact_id).maybeSingle(),
    db.from("projects").select("project_type, stage, created_at").eq("contact_id", e.contact_id).order("created_at", { ascending: false }).limit(10),
  ]);
  const open = ((projects ?? []) as { project_type: string | null; stage: string }[]).filter((p) => isStage(p.stage) && !CLOSED.includes(p.stage));
  const facts = [
    `Known customer: ${[c?.first_name, c?.last_name].filter(Boolean).join(" ") || "on file"}`,
    open.length
      ? `Their open projects with us (this email is not linked to one):\n${open.map((p) => `- ${p.project_type ? label(p.project_type) : "Project"}: ${p.stage.replaceAll("_", " ")}`).join("\n")}`
      : "They have no open project with us.",
  ].join("\n");
  return { situation: { kind: "known_customer", openStages: open.map((p) => p.stage as Stage) }, facts };
}
