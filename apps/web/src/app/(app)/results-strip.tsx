import type { MonthResults } from "@/lib/dashboard/results";
import { money } from "@/lib/region";

// The owner's "This month" numbers (decision Q10), each with last month for comparison. A change is shown as an arrow,
// a word and the number, never by colour alone (DESIGN.md). Definitions live in lib/dashboard/results.ts.

const pct = (n: number, of: number) => (of ? Math.round((n / of) * 100) : null);

export function minutesText(m: number | null) {
  if (m === null) return "—";
  if (m < 1) return "Under 1 min";
  if (m < 60) return `${Math.round(m)} min`;
  if (m < 48 * 60) return `${(m / 60).toFixed(m < 600 ? 1 : 0)} h`;
  return `${Math.round(m / 1440)} days`;
}

type Stat = { label: string; value: string; detail: string; was: string; better: "up" | "down"; now: number | null; before: number | null };

function Change({ now, before, better }: { now: number | null; before: number | null; better: "up" | "down" }) {
  if (now === null || before === null || now === before) return null;
  const up = now > before;
  const good = up === (better === "up");
  return (
    <span className={`text-xs font-medium ${good ? "text-emerald-700" : "text-amber-700"}`}>
      {up ? "↑" : "↓"} {good ? "better" : "worse"}
    </span>
  );
}

export function ResultsStrip({ current: c, previous: p }: { current: MonthResults; previous: MonthResults }) {
  const booked = pct(c.booked, c.leads);
  const bookedBefore = pct(p.booked, p.leads);
  const signed = pct(c.signedAfterConsultation, c.consultations);
  const signedBefore = pct(p.signedAfterConsultation, p.consultations);
  const stats: Stat[] = [
    {
      label: "First response",
      value: minutesText(c.firstResponseMinutes),
      detail: c.leads ? `average for ${c.leads} new lead${c.leads === 1 ? "" : "s"}${c.unanswered ? ` · ${c.unanswered} not answered yet` : ""}` : "no new leads yet",
      was: minutesText(p.firstResponseMinutes),
      better: "down",
      now: c.firstResponseMinutes,
      before: p.firstResponseMinutes,
    },
    {
      label: "Lead → booked",
      value: booked === null ? "—" : `${booked}%`,
      detail: `${c.booked} of ${c.leads} booked a consultation`,
      was: bookedBefore === null ? "—" : `${bookedBefore}%`,
      better: "up",
      now: booked,
      before: bookedBefore,
    },
    {
      label: "Consultation → signed",
      value: signed === null ? "—" : `${signed}%`,
      detail: `${c.signedAfterConsultation} of ${c.consultations} consultations`,
      was: signedBefore === null ? "—" : `${signedBefore}%`,
      better: "up",
      now: signed,
      before: signedBefore,
    },
    {
      label: "Signed job value",
      value: money(c.signedValue),
      detail: `${c.signedJobs} work contract${c.signedJobs === 1 ? "" : "s"} signed`,
      was: money(p.signedValue),
      better: "up",
      now: c.signedValue,
      before: p.signedValue,
    },
  ];

  return (
    <section aria-labelledby="results-title">
      <div className="mb-2 flex items-end justify-between gap-3">
        <h2 id="results-title" className="font-display text-lg">This month</h2>
        <p className="text-xs text-muted">Compared with last month · visible to owners</p>
      </div>
      <div className="grid grid-cols-2 overflow-hidden rounded-xl border border-line bg-card xl:grid-cols-4">
        {stats.map((s, i) => (
          <div key={s.label} className={`p-4 ${i % 2 ? "border-l border-line" : ""} ${i > 1 ? "border-t border-line xl:border-t-0" : ""} ${i === 2 ? "xl:border-l" : ""}`}>
            <p className="eyebrow">{s.label}</p>
            <p className="mt-2 text-2xl font-semibold tabular-nums tracking-tight">{s.value}</p>
            <p className="mt-1 truncate text-xs text-muted" title={s.detail}>{s.detail}</p>
            <p className="mt-2 flex items-center gap-2 text-xs text-subtle">
              <span className="tabular-nums">Last month: {s.was}</span>
              <Change now={s.now} before={s.before} better={s.better} />
            </p>
          </div>
        ))}
      </div>
    </section>
  );
}
