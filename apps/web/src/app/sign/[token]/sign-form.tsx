"use client";

import { useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import { signAction } from "./actions";

export function SignForm({ token, consent, email, colors }: { token: string; consent: string; email: string; colors: { primary: string; accent: string } }) {
  const [name, setName] = useState("");
  const [agree, setAgree] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [pending, start] = useTransition();
  const router = useRouter();

  return (
    <form
      className="mt-6 space-y-4"
      onSubmit={(e) => {
        e.preventDefault();
        start(async () => {
          setError(null);
          const r = await signAction(token, name, agree);
          if (r.ok) router.refresh();
          else setError(r.error ?? "Signing did not go through. Please try again.");
        });
      }}
    >
      <div>
        <label htmlFor="signer" className="mb-1 block text-sm font-medium">Type your full name</label>
        <input
          id="signer"
          value={name}
          onChange={(e) => setName(e.target.value)}
          autoComplete="name"
          required
          minLength={2}
          maxLength={120}
          className="w-full rounded-lg border px-3 py-2.5 text-base outline-none"
          style={{ borderColor: `${colors.accent}88` }}
        />
        {name.trim().length >= 2 && (
          <p className="mt-2 font-display text-3xl italic" aria-hidden>{name.trim()}</p>
        )}
        <p className="mt-1 text-xs opacity-60">Signing as {email}</p>
      </div>
      <label className="flex items-start gap-3 text-sm">
        <input type="checkbox" checked={agree} onChange={(e) => setAgree(e.target.checked)} className="mt-1 h-4 w-4 shrink-0" required />
        <span>{consent}</span>
      </label>
      {error && <p className="rounded-lg bg-red-50 px-3 py-2 text-sm text-red-700">{error}</p>}
      <button
        disabled={pending || name.trim().length < 2 || !agree}
        className="w-full rounded-lg py-3 text-base font-medium text-white disabled:opacity-50"
        style={{ background: colors.primary }}
      >
        {pending ? "Signing…" : "Sign"}
      </button>
    </form>
  );
}
