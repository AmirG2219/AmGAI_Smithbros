import { NextResponse, type NextRequest } from "next/server";
import { createClient } from "@/lib/supabase/server";

// Where a team invite (or a new sign-in link from the owner) lands. The one-time token signs the person in,
// then they choose their own password. A used or expired link goes back to the login page with a clear message.
export async function GET(req: NextRequest) {
  const tokenHash = req.nextUrl.searchParams.get("token_hash") ?? "";
  const type = req.nextUrl.searchParams.get("type");
  if (!tokenHash || (type !== "invite" && type !== "recovery")) return NextResponse.redirect(new URL("/login?error=link", req.url));

  const supabase = await createClient();
  const { error } = await supabase.auth.verifyOtp({ token_hash: tokenHash, type });
  if (error) return NextResponse.redirect(new URL("/login?error=link", req.url));
  return NextResponse.redirect(new URL("/account/password?welcome=1", req.url));
}
