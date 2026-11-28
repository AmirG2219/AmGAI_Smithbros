import type { Metadata } from "next";
import { CONSENT_TEXT, openSigning, tokenOk } from "@/lib/agreements/signing";
import { getCompany, logoUrl } from "@/lib/company";
import { LOCALE, TZ } from "@/lib/region";
import { createAdminClient } from "@/lib/supabase/admin";
import { BrandMark } from "../../brand-mark";
import { SignForm } from "./sign-form";

export const metadata: Metadata = { robots: { index: false, follow: false }, referrer: "no-referrer" };

// The customer's review-and-sign page (decision Q2). Public, in the client's own branding; the private link is the key.
export default async function SignPage({ params }: { params: Promise<{ token: string }> }) {
  const { token } = await params;
  const db = createAdminClient();
  const [view, co] = await Promise.all([tokenOk(token) ? openSigning(db, token) : Promise.resolve({ state: "invalid" as const }), getCompany(db)]);
  const pdf = `/sign/${token}/document`;

  const frame = (children: React.ReactNode) => (
    <main className="min-h-screen px-4 py-8" style={{ background: co.colors.background, color: co.colors.primary }}>
      <div className="mx-auto max-w-3xl">
        <div className="mb-6 flex justify-center">
          <BrandMark brand={{ name: co.name, logo: logoUrl(co) }} className="h-auto w-[120px]" />
        </div>
        <div className="rounded-2xl border bg-white p-6 shadow-sm sm:p-8" style={{ borderColor: `${co.colors.accent}55` }}>
          {children}
        </div>
        <p className="mt-6 text-center text-xs opacity-60">{co.name}</p>
      </div>
    </main>
  );

  if (view.state === "invalid" || view.state === "expired" || view.state === "closed")
    return frame(
      <div className="text-center">
        <h1 className="font-display text-3xl">
          {view.state === "expired" ? "This link has expired" : view.state === "closed" ? "This document was replaced" : "Link not valid"}
        </h1>
        <p className="mt-3 text-sm opacity-75">
          {view.state === "closed"
            ? "It was revised or withdrawn after this link was sent. Please look for a newer email from us, or reply to us and we'll help."
            : `Please reply to the email from ${co.name} and we'll send you a new link.`}
        </p>
      </div>,
    );

  if (view.state === "signed")
    return frame(
      <div className="text-center">
        <h1 className="font-display text-3xl">Signed. Thank you!</h1>
        <p className="mt-3 text-sm opacity-75">
          {view.signerName} signed the {view.documentName} on{" "}
          {new Date(view.signedAt).toLocaleString(LOCALE, { timeZone: TZ, dateStyle: "long", timeStyle: "short" })}. A copy has been emailed to you.
        </p>
        <a href={`${pdf}?download=1`} className="mt-6 inline-block rounded-lg px-5 py-2.5 text-sm font-medium text-white" style={{ background: co.colors.primary }}>
          Download your signed copy
        </a>
      </div>,
    );

  return frame(
    <div>
      <p className="text-xs uppercase tracking-[0.2em]" style={{ color: co.colors.accent }}>Review and sign</p>
      <h1 className="mt-1 font-display text-3xl">{view.documentName}</h1>
      <p className="mt-2 text-sm opacity-75">
        {view.customerName ? `For ${view.customerName}. ` : ""}Please read the document, then sign below. It takes about a minute.
      </p>
      <div className="mt-5 overflow-hidden rounded-xl border" style={{ borderColor: `${co.colors.accent}55` }}>
        <iframe src={pdf} title={view.documentName} className="hidden h-[70vh] w-full sm:block" />
        <a href={pdf} target="_blank" rel="noopener" className="block px-4 py-3 text-sm font-medium underline sm:border-t" style={{ borderColor: `${co.colors.accent}33` }}>
          Open the document in a new tab
        </a>
      </div>
      <SignForm token={token} consent={CONSENT_TEXT} email={view.email} colors={co.colors} />
    </div>,
  );
}
