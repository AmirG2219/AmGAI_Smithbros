import { getCompany, logoUrl } from "@/lib/company";
import { BrandMark } from "../brand-mark";

type SP = { r?: string; t?: string; done?: string; error?: string };

// Public, customer-facing page in the client's own colours (DESIGN.md). Shows a confirm button rather than unsubscribing on load, so link scanners can't do it by accident.
export default async function Unsubscribe({ searchParams }: { searchParams: Promise<SP> }) {
  const { r, t, done, error } = await searchParams;
  const company = await getCompany();
  return (
    <main className="flex min-h-screen items-center justify-center px-4" style={{ background: company.colors.primary }}>
      <div className="w-full max-w-md rounded-2xl bg-white p-8 text-center" style={{ color: company.colors.primary }}>
        <div className="mb-2">
          <BrandMark brand={{ name: company.name, logo: logoUrl(company) }} className="mx-auto h-auto w-[120px]" />
        </div>
        {done ? (
          <>
            <h1 className="mt-1 font-display text-4xl">You&apos;re unsubscribed</h1>
            <p className="mt-3 text-sm opacity-70">You won&apos;t receive marketing emails from us any more.</p>
          </>
        ) : error || !r || !t ? (
          <>
            <h1 className="mt-1 font-display text-4xl">Link not valid</h1>
            <p className="mt-3 text-sm opacity-70">This unsubscribe link is invalid or has expired. Please reply to the email and we&apos;ll remove you.</p>
          </>
        ) : (
          <form action="/api/unsubscribe" method="post">
            <h1 className="mt-1 font-display text-4xl">Unsubscribe</h1>
            <p className="mt-3 text-sm opacity-70">Stop receiving marketing emails from {company.name}?</p>
            <input type="hidden" name="r" value={r} />
            <input type="hidden" name="t" value={t} />
            <button className="mt-6 w-full rounded-lg py-3 font-medium text-white hover:opacity-90" style={{ background: company.colors.primary }}>
              Yes, unsubscribe me
            </button>
          </form>
        )}
      </div>
    </main>
  );
}
