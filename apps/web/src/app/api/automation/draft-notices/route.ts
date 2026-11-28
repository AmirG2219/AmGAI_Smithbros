import { NextResponse, type NextRequest } from "next/server";
import { notifyOwnerOfDrafts } from "@/lib/assistant/notify-owner";
import { automationAuthorized, cronAuthorized } from "@/lib/automation/auth";
import { createAdminClient } from "@/lib/supabase/admin";

// Sweeps up AI drafts the owner has not been told about yet (held back by bundling, or after a failed send).
// Vercel Cron calls GET every 5 minutes; POST runs it on demand (shared secret). New email also triggers a notice
// by itself, so this is the safety net.
async function run() {
  try {
    return NextResponse.json({ ok: true, ...(await notifyOwnerOfDrafts(createAdminClient())) });
  } catch (e) {
    console.error("[automation] draft notices failed:", e);
    return NextResponse.json({ error: "Draft notice run failed" }, { status: 500 });
  }
}

export async function GET(req: NextRequest) {
  if (!cronAuthorized(req)) return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  return run();
}

export async function POST(req: NextRequest) {
  if (!automationAuthorized(req)) return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  return run();
}
