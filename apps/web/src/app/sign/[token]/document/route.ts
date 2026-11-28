import { NextResponse } from "next/server";
import { signingPdf, tokenOk } from "@/lib/agreements/signing";
import { createAdminClient } from "@/lib/supabase/admin";

// The PDF behind a signing link: the document to review, or the signed copy once signed. Never cached or indexed.
export async function GET(req: Request, ctx: { params: Promise<{ token: string }> }) {
  const { token } = await ctx.params;
  if (!tokenOk(token)) return new NextResponse("Not found", { status: 404 });
  const pdf = await signingPdf(createAdminClient(), token);
  if (!pdf) return new NextResponse("This document is no longer available from this link.", { status: 404 });
  const download = new URL(req.url).searchParams.get("download") === "1";
  return new NextResponse(Buffer.from(pdf), {
    headers: {
      "Content-Type": "application/pdf",
      "Content-Disposition": `${download ? "attachment" : "inline"}; filename="agreement.pdf"`,
      "Cache-Control": "private, no-store",
      "X-Robots-Tag": "noindex, nofollow",
      "Referrer-Policy": "no-referrer",
    },
  });
}
