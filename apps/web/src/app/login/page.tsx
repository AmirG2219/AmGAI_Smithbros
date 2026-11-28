import { redirect } from "next/navigation";
import { getCompany, logoUrl } from "@/lib/company";
import { createClient } from "@/lib/supabase/server";
import { BrandMark } from "../brand-mark";
import { ClientAccent } from "../client-accent";

async function signIn(formData: FormData) {
  "use server";
  const supabase = await createClient();
  const { error } = await supabase.auth.signInWithPassword({
    email: String(formData.get("email") ?? ""),
    password: String(formData.get("password") ?? ""),
  });
  if (error) redirect("/login?error=1");
  redirect("/");
}

export default async function LoginPage({
  searchParams,
}: {
  searchParams: Promise<{ error?: string }>;
}) {
  const { error } = await searchParams;
  const company = await getCompany();
  return (
    <main className="app min-h-screen flex items-center justify-center bg-sidebar px-4">
      <ClientAccent company={company} />
      <form
        action={signIn}
        className="w-full max-w-sm rounded-xl bg-card p-8 shadow-xl"
      >
        <div className="mb-3">
          <BrandMark brand={{ name: company.name, logo: logoUrl(company) }} className="mx-auto h-auto w-[120px]" />
        </div>
        <p className="mb-6 text-center text-xs uppercase tracking-[0.3em] text-accent-ink">Command Centre</p>
        <label className="block text-sm mb-1" htmlFor="email">
          Email
        </label>
        <input
          id="email"
          name="email"
          type="email"
          required
          className="mb-4 w-full rounded border border-line bg-white px-3 py-2"
        />
        <label className="block text-sm mb-1" htmlFor="password">
          Password
        </label>
        <input
          id="password"
          name="password"
          type="password"
          required
          className="mb-4 w-full rounded border border-line bg-white px-3 py-2"
        />
        {error && (
          <p className="mb-4 text-sm text-red-700">
            {error === "link"
              ? "That sign-in link has expired or was already used. Ask the owner to send a new one."
              : "Sign-in failed. Check your email and password."}
          </p>
        )}
        <button
          type="submit"
          className="w-full rounded bg-strong py-2 font-medium text-canvas hover:bg-accent"
        >
          Sign in
        </button>
      </form>
    </main>
  );
}
