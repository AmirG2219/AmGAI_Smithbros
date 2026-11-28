import { redirect } from "next/navigation";
import { getMe, type Me } from "@/lib/supabase/session";

// Two roles (decision Q12): Owner (everything, including the team and settings) and Staff (the daily work).
// Server actions use the full-access client, so every one must first confirm who is calling.
// getMe() runs as the signed-in user, and the database only returns the row for an active team member.

// Any active team member: leads, inbox, agreements, clients, consultations.
export async function requireMember(): Promise<Me> {
  const me = await getMe();
  if (!me || (me.role !== "owner" && me.role !== "staff")) redirect("/login");
  return me;
}

// Owner-only areas: the team, settings, approvals. Staff are sent back to the dashboard.
export async function requireOwner(): Promise<Me> {
  const me = await requireMember();
  if (me.role !== "owner") redirect("/");
  return me;
}

export const isOwner = (me: Pick<Me, "role"> | null) => me?.role === "owner";
