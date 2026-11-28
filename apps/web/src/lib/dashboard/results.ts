import type { SupabaseClient } from "@supabase/supabase-js";
import { TZ } from "@/lib/region";
import { zonedToUtc } from "@/lib/timezone";

// "This month" results for the owner (decision Q10): is the system doing its job? Four numbers, each with last month
// beside it, all from records the system already keeps. Months are calendar months in the client's time zone.
//
// - First response: average time from a lead arriving to our first email to them (the automatic estimate counts:
//   that is the promise, "every lead answered in minutes"). Leads not answered yet are left out and counted separately.
// - Lead to booked: of leads that arrived in the month, the share with a consultation booked (not cancelled).
// - Consultation to signed: of consultations held in the month, the share whose project has a signed work contract
//   (signed online, or a paper copy staff verified).
// - Signed job value: the accepted quote totals of work contracts signed in the month.

export type Period = { start: Date; end: Date };

export type MonthResults = {
  firstResponseMinutes: number | null; // average, null when no lead was answered
  unanswered: number;
  leads: number;
  booked: number;
  consultations: number;
  signedAfterConsultation: number;
  signedValue: number;
  signedJobs: number;
};

export type Lead = { id: string; contact_id: string; created_at: string };
export type Outbound = { contact_id: string | null; occurred_at: string };
export type Appointment = { project_id: string; start_at: string; status: string };
export type Contract = { project_id: string; status: string; verified_at: string | null; signed_at: string | null; total: number | null };

const inside = (iso: string | null, p: Period) => !!iso && new Date(iso) >= p.start && new Date(iso) < p.end;
const isSigned = (c: Contract) => c.status === "signed" || c.status === "verified";
const signedAt = (c: Contract) => (c.status === "signed" ? c.signed_at : c.verified_at);

export function computeResults(
  p: Period,
  d: { leads: Lead[]; outbound: Outbound[]; appointments: Appointment[]; contracts: Contract[] },
  now = new Date(),
): MonthResults {
  const leads = d.leads.filter((l) => inside(l.created_at, p));

  const waits: number[] = [];
  for (const l of leads) {
    const t0 = new Date(l.created_at).getTime();
    const first = d.outbound
      .filter((m) => m.contact_id === l.contact_id && new Date(m.occurred_at).getTime() >= t0)
      .reduce<number | null>((min, m) => Math.min(min ?? Infinity, new Date(m.occurred_at).getTime()), null);
    if (first !== null) waits.push((first - t0) / 60_000);
  }

  const live = d.appointments.filter((a) => a.status !== "cancelled");
  const bookedProjects = new Set(live.map((a) => a.project_id));
  const held = new Set(live.filter((a) => inside(a.start_at, p) && new Date(a.start_at) <= now).map((a) => a.project_id));
  const signedProjects = new Set(d.contracts.filter(isSigned).map((c) => c.project_id));
  const signedNow = d.contracts.filter((c) => isSigned(c) && inside(signedAt(c), p));

  return {
    firstResponseMinutes: waits.length ? waits.reduce((a, b) => a + b, 0) / waits.length : null,
    unanswered: leads.length - waits.length,
    leads: leads.length,
    booked: leads.filter((l) => bookedProjects.has(l.id)).length,
    consultations: held.size,
    signedAfterConsultation: [...held].filter((id) => signedProjects.has(id)).length,
    signedValue: signedNow.reduce((sum, c) => sum + (c.total ?? 0), 0),
    signedJobs: signedNow.length,
  };
}

// This calendar month and last, in the client's time zone.
export function monthPeriods(now = new Date(), tz = TZ): { current: Period; previous: Period } {
  const [y, m] = new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit" }).format(now).split("-").map(Number);
  const first = (yy: number, mm: number) => zonedToUtc(`${yy}-${String(mm).padStart(2, "0")}-01T00:00`, tz)!;
  const prev = m === 1 ? [y - 1, 12] : [y, m - 1];
  const next = m === 12 ? [y + 1, 1] : [y, m + 1];
  return {
    current: { start: first(y, m), end: first(next[0], next[1]) },
    previous: { start: first(prev[0], prev[1]), end: first(y, m) },
  };
}

const one = <T,>(v: T | T[] | null | undefined): T | null => (Array.isArray(v) ? (v[0] ?? null) : (v ?? null));

// Loads both months in one batch. `db` is the signed-in owner's client (row security applies).
export async function loadResults(db: SupabaseClient, now = new Date()): Promise<{ current: MonthResults; previous: MonthResults }> {
  const { current, previous } = monthPeriods(now);
  const since = previous.start.toISOString();
  const [leads, outbound, appts, contracts] = await Promise.all([
    db.from("projects").select("id, contact_id, created_at").gte("created_at", since).limit(5000),
    db.from("mail_messages").select("contact_id, occurred_at").eq("direction", "outbound").gte("occurred_at", since).limit(20000),
    db.from("appointments").select("project_id, start_at, status").gte("start_at", since).limit(5000),
    db
      .from("agreements")
      .select("project_id, status, verified_at, final_quotes(total_amount), signature_requests!signature_requests_agreement_id_fkey(signed_at)")
      .eq("document_type", "work_contract")
      .in("status", ["verified", "signed"])
      .limit(5000),
  ]);
  for (const r of [leads, outbound, appts, contracts]) if (r.error) throw r.error;

  const data = {
    leads: (leads.data ?? []) as Lead[],
    outbound: (outbound.data ?? []) as Outbound[],
    appointments: (appts.data ?? []) as Appointment[],
    contracts: ((contracts.data ?? []) as unknown as {
      project_id: string;
      status: string;
      verified_at: string | null;
      final_quotes: { total_amount: number | string | null } | { total_amount: number | string | null }[] | null;
      signature_requests: { signed_at: string | null }[] | null;
    }[]).map((c) => ({
      project_id: c.project_id,
      status: c.status,
      verified_at: c.verified_at,
      signed_at: (c.signature_requests ?? []).map((s) => s.signed_at).filter(Boolean).sort()[0] ?? null,
      total: one(c.final_quotes)?.total_amount != null ? Number(one(c.final_quotes)!.total_amount) : null,
    })),
  };
  return { current: computeResults(current, data, now), previous: computeResults(previous, data, now) };
}
