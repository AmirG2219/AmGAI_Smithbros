import type { SupabaseClient } from "@supabase/supabase-js";
import { companyIntro, type Company } from "@/lib/company";

// The AI's job, decided 2026-11-28 (docs/decisions, AI-1 and AI-5): one mission for every AI task, and for each
// project stage the one next step a reply should move the customer towards. A client can change the steps
// (settings key "ai_playbook", written by the setup script from client.json "playbook"); the mission is fixed.

export const STAGES = [
  "new",
  "estimate_sent",
  "consultation_booked",
  "site_visit_completed",
  "final_quote_sent",
  "customer_accepted",
  "agreement_sent",
  "won",
  "lost",
] as const;
export type Stage = (typeof STAGES)[number];

export type Playbook = Record<Stage, string>;

export const DEFAULT_PLAYBOOK: Playbook = {
  new: "Get any details still missing about the project, then invite them to book a free consultation.",
  estimate_sent: "Invite them to book the free consultation so we can see the space and give an accurate quote.",
  consultation_booked: "Confirm the booked visit and answer questions. If they want a different time, say the team will sort it out (do not offer times yourself).",
  site_visit_completed: "Thank them and say the written quote is being prepared; do not state or guess any figure.",
  final_quote_sent: "Answer their questions about the quote and ask whether they would like to go ahead.",
  customer_accepted: "Thank them and say the agreement is being prepared for them to review and sign.",
  agreement_sent: "Help them review the agreement and ask them to sign it using the \"Review and sign\" button in the agreement email (we can resend it if they can't find it), so the work can be scheduled.",
  won: "Be helpful and keep them happy. Once the work is finished, a short request for a review or referral is welcome.",
  lost: "Be polite with no pressure, and leave the door open for the future.",
};

// The rules that hold at every stage. Kept here so every AI task states them the same way.
export const HARD_RULES =
  "Never invent or guess prices, discounts, dates, times, availability, warranties or promises. " +
  "Anything about money, discounts, complaints, refunds or contract terms gets a short holding reply and is flagged for the owner.";

export function mission(c: Company): string {
  return (
    `Your mission: help ${companyIntro(c)} turn every inquiry into a booked consultation, and every consultation into a signed job. ` +
    "Respond helpfully, always move the customer one clear step forward, and never invent a fact."
  );
}

export function parsePlaybook(v: unknown): Playbook {
  const out = { ...DEFAULT_PLAYBOOK };
  if (v && typeof v === "object")
    for (const s of STAGES) {
      const step = (v as Record<string, unknown>)[s];
      if (typeof step === "string" && step.trim()) out[s] = step.trim().slice(0, 400);
    }
  return out;
}

export async function loadPlaybook(db: SupabaseClient): Promise<Playbook> {
  const { data } = await db.from("settings").select("value").eq("key", "ai_playbook").maybeSingle();
  return parsePlaybook(data?.value);
}

export const isStage = (s: unknown): s is Stage => typeof s === "string" && (STAGES as readonly string[]).includes(s);

// What a reply should aim for, given what we know about the customer.
export type Situation =
  | { kind: "project"; stage: Stage } // the email is linked to one project
  | { kind: "known_customer"; openStages: Stage[] } // a known customer, but which project is not certain
  | { kind: "unknown_sender" }; // nobody we know: possibly a new lead

export function nextStepFor(p: Playbook, s: Situation): string {
  if (s.kind === "project") return p[s.stage];
  if (s.kind === "known_customer")
    return s.openStages.length === 1
      ? `${p[s.openStages[0]]} (This customer has one open project; if the email seems to be about something else, ask.)`
      : s.openStages.length > 1
        ? "This customer has more than one open project. If it is not clear which one the email is about, ask them, then help with that project's next step."
        : "This is an existing customer with no open project: help with their question, and if they describe new work, invite them to book a free consultation.";
  return "This sender is not on file: they may be a new lead. Help with their question, ask for any project details needed, and invite them to book a free consultation.";
}
