import { NextResponse, type NextRequest } from "next/server";
import { automationAuthorized, cronAuthorized } from "@/lib/automation/auth";
import { REMINDER_HOUR, runLeadReminders } from "@/lib/leads/reminders";
import { TZ, localHour } from "@/lib/region";
import { createAdminClient } from "@/lib/supabase/admin";

// Booking reminders for leads who have not booked. The app decides who is due and sends the email.
// Vercel Cron calls GET every hour (vercel.json is shared by every client's copy, and clients live in different time
// zones), and the run only goes ahead at REMINDER_HOUR in this client's own time zone. Each reminder is sent once.
// POST runs it now (manual run or n8n, shared secret). Add ?dry=1 to see who would be reminded without sending.
async function run(dryRun: boolean) {
  try {
    const result = await runLeadReminders(createAdminClient(), { dryRun });
    return NextResponse.json({ ok: true, ...result });
  } catch (e) {
    console.error("[automation] lead reminders failed:", e);
    return NextResponse.json({ error: "Reminder run failed" }, { status: 500 });
  }
}

export async function GET(req: NextRequest) {
  if (!cronAuthorized(req)) return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  if (localHour(new Date(), TZ) !== REMINDER_HOUR) return NextResponse.json({ ok: true, skipped: `runs at ${REMINDER_HOUR}:00 ${TZ}` });
  return run(false);
}

export async function POST(req: NextRequest) {
  if (!automationAuthorized(req)) return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  return run(req.nextUrl.searchParams.get("dry") === "1");
}
