import type { SupabaseClient } from "@supabase/supabase-js";
import { getCompany } from "@/lib/company";
import { emailEnabled, sendEmail } from "@/lib/email/resend";
import { teamInviteEmail } from "@/lib/email/templates";

// The client's team (decision Q12): Owners run everything, Staff do the daily work. Only an owner calls these,
// with the full-access client. A person's login lives in Supabase Auth; app_users says who they are to the dashboard.
//
// Invites: the app makes the sign-in link itself and sends it through our own email (Resend). Supabase's built-in
// mail only reaches members of the Supabase organisation, so it cannot invite a client's staff. When sending is off,
// the owner gets the link to pass on. The link works once; the person then sets their own password.

export type Role = "owner" | "staff";
export const ROLES: Role[] = ["owner", "staff"];

export type Member = {
  id: string;
  name: string;
  email: string | null;
  role: Role;
  active: boolean;
  joined: boolean; // has signed in at least once
  lastSignIn: string | null;
};

const appUrl = () => (process.env.APP_URL ?? "http://localhost:3000").replace(/\/$/, "");
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export async function listTeam(db: SupabaseClient): Promise<Member[]> {
  const [{ data: rows, error }, auth] = await Promise.all([
    db.from("app_users").select("id, display_name, role, is_active, created_at").order("created_at", { ascending: true }),
    db.auth.admin.listUsers({ perPage: 200 }),
  ]);
  if (error) throw error;
  const users = new Map((auth.data?.users ?? []).map((u) => [u.id, u]));
  return ((rows ?? []) as { id: string; display_name: string; role: Role; is_active: boolean }[]).map((r) => {
    const u = users.get(r.id);
    return {
      id: r.id,
      name: r.display_name,
      email: u?.email ?? null,
      role: r.role,
      active: r.is_active,
      joined: !!u?.last_sign_in_at,
      lastSignIn: u?.last_sign_in_at ?? null,
    };
  });
}

export type InviteResult = { ok: true; link: string; emailed: boolean } | { ok: false; error: string };
type Sent = { ok: true; link: string; emailed: boolean; userId: string } | { ok: false; error: string };

// Makes a one-time sign-in link for the person and emails it when sending is on.
async function sendInvite(db: SupabaseClient, email: string, name: string, inviter: string, type: "invite" | "recovery", extra?: object): Promise<Sent> {
  const { data, error } = await db.auth.admin.generateLink(
    type === "invite" ? { type, email, options: { data: extra } } : { type, email },
  );
  if (error || !data?.properties?.hashed_token || !data.user) return { ok: false, error: error?.message ?? "Could not create the invite link." };
  const link = `${appUrl()}/auth/confirm?token_hash=${encodeURIComponent(data.properties.hashed_token)}&type=${type}`;

  let emailed = false;
  if (emailEnabled()) {
    const mail = teamInviteEmail(await getCompany(db), { name, inviter, url: link });
    const r = await sendEmail({ to: [email], ...mail, idempotencyKey: `team-invite:${data.properties.hashed_token}` });
    emailed = r.ok;
    if (!r.ok) console.error(`[team] invite email failed (${r.code}): ${r.summary}`);
  }
  return { ok: true, link, emailed, userId: data.user.id };
}

export async function inviteMember(db: SupabaseClient, inviter: string, input: { email: string; name: string; role: Role }): Promise<InviteResult> {
  const email = input.email.trim().toLowerCase();
  const name = input.name.trim().slice(0, 100);
  if (!EMAIL.test(email)) return { ok: false, error: "Enter a valid email address." };
  if (!name) return { ok: false, error: "Enter their name." };
  if (!ROLES.includes(input.role)) return { ok: false, error: "Choose Owner or Staff." };

  let sent = await sendInvite(db, email, name, inviter, "invite", { display_name: name });
  if (!sent.ok) {
    // They may already have a login (for example, someone removed from the team earlier): re-use it with a sign-in link.
    const { data } = await db.auth.admin.listUsers({ perPage: 200 });
    const existingId = data?.users.find((u) => u.email?.toLowerCase() === email)?.id;
    if (!existingId) return sent;
    const { data: onTeam } = await db.from("app_users").select("id").eq("id", existingId).maybeSingle();
    if (onTeam) return { ok: false, error: "This person is already on the team." };
    sent = await sendInvite(db, email, name, inviter, "recovery");
    if (!sent.ok) return sent;
  }

  const { error } = await db.from("app_users").upsert({ id: sent.userId, display_name: name, role: input.role, is_active: true }, { onConflict: "id" });
  if (error) return { ok: false, error: "Could not add them to the team. Please try again." };
  return { ok: true, link: sent.link, emailed: sent.emailed };
}

// A new link for someone who has not signed in yet (links work once and expire).
export async function resendInvite(db: SupabaseClient, inviter: string, userId: string): Promise<InviteResult> {
  const member = (await listTeam(db)).find((m) => m.id === userId);
  if (!member?.email) return { ok: false, error: "That team member could not be found." };
  if (member.joined) return { ok: false, error: "They have already signed in. They can use “Forgot password” or you can reset it." };
  const sent = await sendInvite(db, member.email, member.name, inviter, "recovery");
  return sent.ok ? { ok: true, link: sent.link, emailed: sent.emailed } : sent;
}

// The team must always keep at least one active owner, or nobody could manage it.
async function wouldLeaveNoOwner(db: SupabaseClient, userId: string): Promise<boolean> {
  const { data } = await db.from("app_users").select("id").eq("role", "owner").eq("is_active", true);
  return !(data ?? []).some((r) => r.id !== userId);
}

export async function setRole(db: SupabaseClient, userId: string, role: Role): Promise<{ ok: boolean; error?: string }> {
  if (!ROLES.includes(role)) return { ok: false, error: "Choose Owner or Staff." };
  if (role === "staff" && (await wouldLeaveNoOwner(db, userId))) return { ok: false, error: "The team needs at least one active owner." };
  const { error } = await db.from("app_users").update({ role }).eq("id", userId);
  return error ? { ok: false, error: "Could not change the role." } : { ok: true };
}

// Deactivated people cannot sign in (their login is blocked) and see nothing (row security). History stays.
export async function setActive(db: SupabaseClient, userId: string, active: boolean): Promise<{ ok: boolean; error?: string }> {
  if (!active && (await wouldLeaveNoOwner(db, userId))) return { ok: false, error: "The team needs at least one active owner." };
  const { error } = await db.from("app_users").update({ is_active: active }).eq("id", userId);
  if (error) return { ok: false, error: "Could not update them." };
  const ban = await db.auth.admin.updateUserById(userId, { ban_duration: active ? "none" : "876000h" });
  if (ban.error) console.error("[team] login block update failed:", ban.error.message);
  return { ok: true };
}
