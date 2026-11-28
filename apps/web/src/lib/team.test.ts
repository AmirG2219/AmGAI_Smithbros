import { test, beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { SupabaseClient } from "@supabase/supabase-js";
import { inviteMember, setActive, setRole } from "./team";

// Owner and Staff (decision Q12). In-memory stand-ins for the database and Supabase Auth; no network.

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>;

function fakeDb(users: Row[], logins: Row[] = []) {
  const bans: Record<string, string> = {};
  const from = (table: string) => {
    const filters: ((r: Row) => boolean)[] = [];
    let patch: Row | null = null;
    let upsert: Row | null = null;
    const rows = () => (table === "app_users" ? users : table === "settings" ? [] : []);
    const b: any = {
      select: () => b,
      eq: (k: string, v: unknown) => (filters.push((r) => r[k] === v), b),
      order: () => b,
      update: (p: Row) => ((patch = p), b),
      upsert: (r: Row) => ((upsert = r), b),
      maybeSingle: () => run().then((r) => ({ data: r.data?.[0] ?? null, error: null })),
      then: (res: any, rej: any) => run().then(res, rej),
    };
    async function run(): Promise<{ data: Row[] | null; error: null }> {
      if (upsert) {
        const i = users.findIndex((u) => u.id === upsert!.id);
        if (i >= 0) Object.assign(users[i], upsert);
        else users.push({ ...upsert });
        return { data: null, error: null };
      }
      const hit = rows().filter((r) => filters.every((f) => f(r)));
      if (patch) for (const r of hit) Object.assign(r, patch);
      return { data: hit, error: null };
    }
    return b;
  };
  const auth = {
    admin: {
      listUsers: async () => ({ data: { users: logins }, error: null }),
      generateLink: async ({ type, email }: { type: string; email: string }) => {
        const existing = logins.find((l) => l.email === email);
        if (type === "invite" && existing) return { data: null, error: { message: "A user with this email address has already been registered" } };
        const user = existing ?? { id: `u-${logins.length + 1}`, email };
        if (!existing) logins.push(user);
        return { data: { properties: { hashed_token: `tok-${user.id}` }, user }, error: null };
      },
      updateUserById: async (id: string, p: { ban_duration: string }) => ((bans[id] = p.ban_duration), { error: null }),
    },
  };
  return { db: { from, auth } as unknown as SupabaseClient, users, logins, bans };
}

const saved = { ...process.env };
beforeEach(() => {
  process.env.APP_URL = "https://app.example";
  delete process.env.EMAIL_SENDING_ENABLED; // invites are returned as a link, not emailed
});
afterEach(() => {
  process.env = { ...saved };
});

test("inviting creates the login and the team member, and returns a one-time link to pass on when email is off", async () => {
  const f = fakeDb([{ id: "owner-1", role: "owner", is_active: true }]);
  const r = await inviteMember(f.db, "Paul", { email: " Madison@Example.com ", name: "Madison", role: "staff" });
  assert.ok(r.ok);
  assert.equal(r.emailed, false);
  assert.equal(r.link, "https://app.example/auth/confirm?token_hash=tok-u-1&type=invite");
  assert.deepEqual(f.users[1], { id: "u-1", display_name: "Madison", role: "staff", is_active: true });
  assert.equal(f.logins[0].email, "madison@example.com", "the address is normalised");
});

test("bad input and people already on the team are refused", async () => {
  const f = fakeDb([{ id: "u-1", role: "staff", is_active: true }], [{ id: "u-1", email: "amy@example.com" }]);
  assert.deepEqual(await inviteMember(f.db, "Paul", { email: "not-an-email", name: "X", role: "staff" }), { ok: false, error: "Enter a valid email address." });
  assert.deepEqual(await inviteMember(f.db, "Paul", { email: "a@b.co", name: " ", role: "staff" }), { ok: false, error: "Enter their name." });
  assert.deepEqual(await inviteMember(f.db, "Paul", { email: "amy@example.com", name: "Amy", role: "staff" }), { ok: false, error: "This person is already on the team." });
});

test("someone with an old login who is not on the team is re-added with a sign-in link", async () => {
  const f = fakeDb([{ id: "owner-1", role: "owner", is_active: true }], [{ id: "u-9", email: "back@example.com" }]);
  const r = await inviteMember(f.db, "Paul", { email: "back@example.com", name: "Back Again", role: "staff" });
  assert.ok(r.ok);
  assert.match(r.link, /type=recovery$/);
  assert.equal(f.users.find((u) => u.id === "u-9")?.role, "staff");
});

test("the team always keeps an active owner: the last one cannot be demoted or deactivated", async () => {
  const f = fakeDb([
    { id: "o1", role: "owner", is_active: true },
    { id: "s1", role: "staff", is_active: true },
  ]);
  assert.deepEqual(await setRole(f.db, "o1", "staff"), { ok: false, error: "The team needs at least one active owner." });
  assert.deepEqual(await setActive(f.db, "o1", false), { ok: false, error: "The team needs at least one active owner." });
  assert.deepEqual(await setRole(f.db, "s1", "owner"), { ok: true });
  assert.deepEqual(await setRole(f.db, "o1", "staff"), { ok: true }, "now there is another owner");
});

test("deactivating blocks the login and reactivating unblocks it", async () => {
  const f = fakeDb([
    { id: "o1", role: "owner", is_active: true },
    { id: "s1", role: "staff", is_active: true },
  ]);
  assert.deepEqual(await setActive(f.db, "s1", false), { ok: true });
  assert.equal(f.users[1].is_active, false);
  assert.equal(f.bans.s1, "876000h");
  await setActive(f.db, "s1", true);
  assert.equal(f.bans.s1, "none");
});

test("only owners reach the team: the page and every team action check for an owner, and the menu hides Team from staff", () => {
  const read = (p: string) => readFileSync(new URL(`../${p}`, import.meta.url), "utf8");
  const actions = read("app/(app)/team/actions.ts");
  const exported = actions.match(/export async function \w+/g) ?? [];
  assert.equal((actions.match(/await requireOwner\(\)/g) ?? []).length, exported.length);
  assert.match(read("app/(app)/team/page.tsx"), /await requireOwner\(\)/);
  assert.match(read("app/(app)/nav.tsx"), /\/team"[\s\S]*ownerOnly: true/);
  assert.match(read("app/(app)/nav.tsx"), /!i\.ownerOnly \|\| role === "owner"/);
});

test("the database maps the old roles and keeps owner-only approvals", () => {
  const sql = readFileSync(new URL("../../../../supabase/migrations/20261128160000_owner_staff_roles.sql", import.meta.url), "utf8");
  assert.match(sql, /set role = case role when 'admin' then 'owner' else 'staff' end/);
  assert.match(sql, /check \(role in \('owner', 'staff'\)\)/);
  assert.match(sql, /demo_mode changes require updated_by = an active owner/);
  assert.match(sql, /agreement_template_versions: approval requires an active owner/);
  assert.match(sql, /agreements: verification requires an active team member/);
});
