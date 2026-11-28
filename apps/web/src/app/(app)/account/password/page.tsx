import { redirect } from "next/navigation";
import { requireMember } from "@/lib/auth";
import { createClient } from "@/lib/supabase/server";
import { Card, PageHeader } from "../../ui";

const MIN = 10;

async function savePassword(formData: FormData) {
  "use server";
  await requireMember();
  const password = String(formData.get("password") ?? "");
  const repeat = String(formData.get("repeat") ?? "");
  if (password.length < MIN) redirect("/account/password?error=short");
  if (password !== repeat) redirect("/account/password?error=match");
  const { error } = await (await createClient()).auth.updateUser({ password });
  if (error) redirect("/account/password?error=failed");
  redirect("/");
}

const ERRORS: Record<string, string> = {
  short: `Use at least ${MIN} characters.`,
  match: "The two passwords don't match.",
  failed: "That didn't work. Please try again, or choose a different password.",
};

// Set or change your own password. New team members land here from their invite link.
export default async function PasswordPage({ searchParams }: { searchParams: Promise<{ welcome?: string; error?: string }> }) {
  const me = await requireMember();
  const { welcome, error } = await searchParams;
  const input = "w-full rounded-lg border border-line bg-surface px-3 py-2.5 text-sm outline-none focus:border-accent";
  return (
    <div className="mx-auto max-w-md">
      <PageHeader eyebrow="Your account" title={welcome ? `Welcome, ${me.display_name.split(/\s+/)[0]}` : "Change password"} />
      <Card className="p-6">
        {welcome && <p className="mb-4 text-sm text-muted">Choose a password. You&apos;ll use it with your email address to sign in from now on.</p>}
        <form action={savePassword} className="space-y-4">
          <div>
            <label htmlFor="password" className="mb-1 block text-sm">New password</label>
            <input id="password" name="password" type="password" autoComplete="new-password" minLength={MIN} required className={input} />
            <p className="mt-1 text-xs text-muted">At least {MIN} characters.</p>
          </div>
          <div>
            <label htmlFor="repeat" className="mb-1 block text-sm">Type it again</label>
            <input id="repeat" name="repeat" type="password" autoComplete="new-password" minLength={MIN} required className={input} />
          </div>
          {error && ERRORS[error] && <p className="text-sm text-red-700">{ERRORS[error]}</p>}
          <button className="w-full rounded-lg bg-strong py-2.5 text-sm font-medium text-canvas hover:bg-accent">Save password</button>
        </form>
      </Card>
    </div>
  );
}
