import { redirect } from "next/navigation";
import { getCompany, logoUrl } from "@/lib/company";
import { loadNavCounts } from "@/lib/dashboard/overview";
import { createClient } from "@/lib/supabase/server";
import { getMe } from "@/lib/supabase/session";
import { supportConfig } from "@/lib/support";
import { ClientAccent } from "../client-accent";
import { AppShell, preferenceScript } from "./shell";

async function signOut() {
  "use server";
  const supabase = await createClient();
  await supabase.auth.signOut();
  redirect("/login");
}

export default async function AppLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  const me = await getMe();
  const help = supportConfig();
  if (!me) redirect("/login");

  if (!me || (me.role !== "owner" && me.role !== "staff")) {
    return (
      <main className="p-10">
        <p>This account has no dashboard access.</p>
        <form action={signOut}>
          <button className="mt-4 underline">Sign out</button>
        </form>
      </main>
    );
  }

  // Badge counts for the sidebar. They refresh whenever a page or action revalidates; there is no background polling.
  const [counts, company] = await Promise.all([loadNavCounts(await createClient()).catch(() => null), getCompany()]);

  return (
    <>
      <script dangerouslySetInnerHTML={{ __html: preferenceScript }} />
      <ClientAccent company={company} />
      <AppShell brand={{ name: company.name, logo: logoUrl(company) }} user={{ name: me.display_name, role: me.role }} help={help} counts={counts} signOut={signOut}>
        {children}
      </AppShell>
    </>
  );
}
