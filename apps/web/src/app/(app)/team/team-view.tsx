"use client";

import { useState, useTransition } from "react";
import { Copy, MailPlus, UserPlus } from "lucide-react";
import type { Member, Role } from "@/lib/team";
import { Card } from "../ui";
import { changeActive, changeRole, invite, resend } from "./actions";

const input = "w-full rounded-lg border border-line bg-surface px-3 py-2 text-sm outline-none focus:border-accent";
const ghost = "inline-flex items-center gap-1.5 rounded-lg border border-line px-3 py-1.5 text-xs hover:bg-line/60 disabled:opacity-50";

// Shown after an invite: whether it was emailed, and the link to pass on by hand when it was not.
function LinkNotice({ link, emailed, onClose }: { link: string; emailed: boolean; onClose: () => void }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="mb-4 rounded-xl border border-accent/40 bg-canvas/60 p-4 text-sm">
      <p className="mb-2">
        {emailed
          ? "Invite sent by email. You can also copy the link below."
          : "Email sending isn't switched on yet, so send them this link yourself (text or email). It works once."}
      </p>
      <div className="flex gap-2">
        <input readOnly value={link} className={`${input} font-mono text-xs`} onFocus={(e) => e.currentTarget.select()} aria-label="Invite link" />
        <button
          type="button"
          className={ghost}
          onClick={async () => {
            await navigator.clipboard.writeText(link);
            setCopied(true);
          }}
        >
          <Copy size={13} /> {copied ? "Copied" : "Copy"}
        </button>
      </div>
      <button type="button" onClick={onClose} className="mt-2 text-xs text-muted underline">Done</button>
    </div>
  );
}

export function TeamView({ team, meId }: { team: Member[]; meId: string }) {
  const [adding, setAdding] = useState(false);
  const [form, setForm] = useState({ name: "", email: "", role: "staff" as Role });
  const [notice, setNotice] = useState<{ link: string; emailed: boolean } | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [pending, start] = useTransition();

  const run = (fn: () => Promise<{ ok: boolean; error?: string; link?: string; emailed?: boolean }>) =>
    start(async () => {
      setError(null);
      const r = await fn();
      if (!r.ok) setError(r.error ?? "That didn't work. Please try again.");
      else if (r.link) setNotice({ link: r.link, emailed: !!r.emailed });
    });

  return (
    <div>
      {notice && <LinkNotice {...notice} onClose={() => setNotice(null)} />}
      {error && <p className="mb-4 rounded-lg bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}

      <Card className="mb-4 p-0">
        <ul className="divide-y divide-line">
          {team.map((m) => (
            <li key={m.id} className="flex flex-wrap items-center gap-3 px-4 py-3">
              <div className="min-w-0 flex-1">
                <p className="truncate text-sm font-medium">
                  {m.name} {m.id === meId && <span className="text-xs text-muted">(you)</span>}
                </p>
                <p className="truncate text-xs text-muted">
                  {m.email ?? "no email"} · {!m.active ? "Deactivated" : m.joined ? "Active" : "Invited, hasn't signed in yet"}
                </p>
              </div>
              <select
                aria-label={`Role for ${m.name}`}
                value={m.role}
                disabled={pending || !m.active}
                onChange={(e) => run(() => changeRole(m.id, e.target.value as Role))}
                className="rounded-lg border border-line bg-surface px-2 py-1.5 text-xs"
              >
                <option value="owner">Owner</option>
                <option value="staff">Staff</option>
              </select>
              {m.active && !m.joined && (
                <button type="button" disabled={pending} className={ghost} onClick={() => run(() => resend(m.id))}>
                  <MailPlus size={13} /> New invite link
                </button>
              )}
              {m.id !== meId && (
                <button
                  type="button"
                  disabled={pending}
                  className={ghost}
                  onClick={() => {
                    if (m.active && !confirm(`Deactivate ${m.name}? They won't be able to sign in.`)) return;
                    run(() => changeActive(m.id, !m.active));
                  }}
                >
                  {m.active ? "Deactivate" : "Reactivate"}
                </button>
              )}
            </li>
          ))}
        </ul>
      </Card>

      {adding ? (
        <Card className="p-4">
          <form
            className="grid gap-3 sm:grid-cols-[1fr_1fr_auto_auto] sm:items-end"
            onSubmit={(e) => {
              e.preventDefault();
              run(async () => {
                const r = await invite(form);
                if (r.ok) {
                  setAdding(false);
                  setForm({ name: "", email: "", role: "staff" });
                }
                return r;
              });
            }}
          >
            <label className="text-sm">
              Name
              <input required value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} className={`${input} mt-1`} />
            </label>
            <label className="text-sm">
              Email
              <input required type="email" value={form.email} onChange={(e) => setForm({ ...form, email: e.target.value })} className={`${input} mt-1`} />
            </label>
            <label className="text-sm">
              Role
              <select value={form.role} onChange={(e) => setForm({ ...form, role: e.target.value as Role })} className={`${input} mt-1`}>
                <option value="staff">Staff</option>
                <option value="owner">Owner</option>
              </select>
            </label>
            <div className="flex gap-2">
              <button disabled={pending} className="rounded-lg bg-strong px-4 py-2 text-sm font-medium text-canvas hover:bg-accent disabled:opacity-50">
                {pending ? "Inviting…" : "Send invite"}
              </button>
              <button type="button" onClick={() => setAdding(false)} className={ghost}>Cancel</button>
            </div>
          </form>
        </Card>
      ) : (
        <button type="button" onClick={() => setAdding(true)} className="inline-flex items-center gap-2 rounded-lg bg-strong px-4 py-2 text-sm font-medium text-canvas hover:bg-accent">
          <UserPlus size={16} /> Add a team member
        </button>
      )}
    </div>
  );
}
