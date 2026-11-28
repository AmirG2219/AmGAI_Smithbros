"use server";

import { revalidatePath } from "next/cache";
import { requireOwner } from "@/lib/auth";
import { createAdminClient } from "@/lib/supabase/admin";
import { inviteMember, resendInvite, setActive, setRole, type InviteResult, type Role } from "@/lib/team";

// Owner-only: every action checks the caller is an active owner before touching anything.

const ID = /^[0-9a-f-]{36}$/i;

export async function invite(input: { email: string; name: string; role: Role }): Promise<InviteResult> {
  const me = await requireOwner();
  const r = await inviteMember(createAdminClient(), me.display_name, input);
  revalidatePath("/team");
  return r;
}

export async function resend(userId: string): Promise<InviteResult> {
  const me = await requireOwner();
  if (!ID.test(userId)) return { ok: false, error: "That didn't work. Please try again." };
  return resendInvite(createAdminClient(), me.display_name, userId);
}

export async function changeRole(userId: string, role: Role): Promise<{ ok: boolean; error?: string }> {
  await requireOwner();
  if (!ID.test(userId)) return { ok: false, error: "That didn't work. Please try again." };
  const r = await setRole(createAdminClient(), userId, role);
  revalidatePath("/team");
  return r;
}

export async function changeActive(userId: string, active: boolean): Promise<{ ok: boolean; error?: string }> {
  await requireOwner();
  if (!ID.test(userId)) return { ok: false, error: "That didn't work. Please try again." };
  const r = await setActive(createAdminClient(), userId, active);
  revalidatePath("/team");
  return r;
}
