import { logoUrl, type Company } from "@/lib/company";
import { LABELS } from "@/lib/leads/inquiry";
import { CURRENCY, LOCALE, TZ, money } from "@/lib/region";

// Email content lives in code. Every template speaks for the client company passed in (name, logo, colours);
// the wording is a placeholder until the client approves the real copy.

export { money };

const esc = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

const label = (v: string) => v.replaceAll("_", " ");

export function brandHeader(co: Company) {
  const src = logoUrl(co);
  return `<div style="background:${co.colors.primary};padding:18px 24px">${
    src
      ? `<img src="${esc(src)}" width="96" alt="${esc(co.name)}" style="display:block;border:0;height:auto">`
      : `<div style="font-size:11px;letter-spacing:3px;color:${co.colors.highlight}">${esc(co.name.toUpperCase())}</div>`
  }</div>`;
}

function shell(co: Company, inner: string) {
  return `<div style="background:${co.colors.background};padding:24px;font-family:Arial,Helvetica,sans-serif;color:${co.colors.primary}">
<div style="max-width:560px;margin:0 auto;background:#fdfbf7;border:1px solid #e8dfd0;border-radius:12px;overflow:hidden">
${brandHeader(co)}
<div style="padding:24px;font-size:15px;line-height:1.6">${inner}</div></div></div>`;
}

const button = (co: Company, href: string, text: string) =>
  `<p><a href="${esc(href)}" style="display:inline-block;background:${co.colors.primary};color:${co.colors.background};padding:12px 22px;border-radius:8px;text-decoration:none">${text}</a></p>`;
const signoff = (co: Company) => `<p style="color:#8a7b6c;font-size:13px">${esc(co.name)}</p>`;

export type EstimateEmailInput = {
  firstName: string;
  projectType: string;
  material: string;
  squareFootage: number | null;
  min: number;
  max: number;
  bookingUrl: string | null;
};

// The automatic preliminary estimate. Always labelled as a non-binding range that depends on an on-site inspection.
export function customerEstimateEmail(co: Company, i: EstimateEmailInput) {
  const range = `${money(i.min)} – ${money(i.max)} ${CURRENCY}`;
  const what = `${label(i.projectType)}, ${i.material}${i.squareFootage ? `, about ${i.squareFootage} sq ft` : ""}`;
  const subject = `Your ${co.name} preliminary estimate`;

  const html = shell(co, `
<p>Hi ${esc(i.firstName)},</p>
<p>Thanks for contacting ${esc(co.name)}. Based on what you told us (${esc(what)}), your preliminary estimate is:</p>
<p style="font-size:26px;margin:16px 0;color:${co.colors.primary}"><b>${esc(range)}</b><br><span style="font-size:12px;color:#8a7b6c">Before tax.</span></p>
<p style="background:${co.colors.background};border:1px solid #e8dfd0;padding:10px 12px;border-radius:8px;font-size:13px"><b>This is a non-binding estimate, not a quote.</b> It is subject to an on-site inspection, and the final price may be higher or lower. We will give you a written final quote after we have seen the space.</p>
<p>One of our team will be in touch to arrange your free inspection.</p>
${i.bookingUrl ? button(co, i.bookingUrl, "Book your inspection") : ""}
${signoff(co)}`);

  const text = `Hi ${i.firstName},

Thanks for contacting ${co.name}. Based on what you told us (${what}), your preliminary estimate is ${range}, before tax.

This is a non-binding estimate, not a quote. It is subject to an on-site inspection, and the final price may be higher or lower. We will give you a written final quote after we have seen the space.

One of our team will be in touch to arrange your free inspection.
${i.bookingUrl ? `Book here: ${i.bookingUrl}
` : ""}
${co.name}`;

  return { subject, html, text };
}

// Sent when we cannot give a responsible price automatically. No figure, just a promise of follow-up.
export function acknowledgmentEmail(co: Company, i: { firstName: string; bookingUrl: string | null }) {
  const subject = `We received your ${co.name} inquiry`;
  const html = shell(co, `
<p>Hi ${esc(i.firstName)},</p>
<p>Thanks for contacting ${esc(co.name)}. We have received the details of your project.</p>
<p>One of our team will review them and get back to you shortly to arrange a free inspection, after which we will provide an accurate quote.</p>
${i.bookingUrl ? button(co, i.bookingUrl, "Book your inspection") : ""}
${signoff(co)}`);
  const text = `Hi ${i.firstName},

Thanks for contacting ${co.name}. We have received the details of your project.

One of our team will review them and get back to you shortly to arrange a free inspection, after which we will provide an accurate quote.
${i.bookingUrl ? `Book here: ${i.bookingUrl}
` : ""}
${co.name}`;
  return { subject, html, text };
}

// Automatic nudge for a website lead who has not booked yet. Fixed wording: no price, nothing promised beyond the inspection.
export function bookingReminderEmail(co: Company, i: { firstName: string; bookingUrl: string; reminder: 1 | 2 }) {
  const last = i.reminder === 2;
  const subject = last ? `Last note: book your free ${co.name} inspection` : `Ready to book your free ${co.name} inspection?`;
  const intro = last
    ? "Just a last note about your project. We would still love to take a look and give you an accurate quote, and the inspection is free."
    : "Thanks again for your inquiry. The next step is a free inspection, so we can see the space and give you an accurate quote.";
  const optOut = "If you have already booked, or would rather not hear from us, just reply to this email and let us know.";
  const html = shell(co, `
<p>Hi ${esc(i.firstName)},</p>
<p>${esc(intro)}</p>
${button(co, i.bookingUrl, "Book your inspection")}
<p style="color:#5a4d42;font-size:13px">${esc(optOut)}</p>
${signoff(co)}`);
  const text = `Hi ${i.firstName},\n\n${intro}\n\nBook here: ${i.bookingUrl}\n\n${optOut}\n\n${co.name}`;
  return { subject, html, text };
}

export type StaffAlertInput = {
  name: string;
  email: string;
  phone: string | null;
  city: string | null;
  projectType: string;
  squareFootage: number | null;
  timeline: string;
  rooms: string[];
  species: string[];
  pattern: string | null;
  finish: string | null;
  preferredContact: string | null;
  notes: string | null;
  score: number | null;
  classification: string | null;
  estimate: { min: number; max: number; isSample: boolean } | null;
  submittedAt: Date;
  dashboardUrl: string;
};

const pretty = (v: string) => LABELS[v] ?? v.replaceAll("_", " ").replace(/^./, (c) => c.toUpperCase());

export function staffAlertEmail(co: Company, i: StaffAlertInput) {
  const rating = i.classification ? `${i.classification.toUpperCase()} (${i.score})` : "Unrated";
  const rows: [string, string][] = [
    ["Name", i.name],
    ["Phone", i.phone ?? "—"],
    ["Email", i.email],
    ["Project type", pretty(i.projectType)],
    ["Square footage", i.squareFootage ? `${i.squareFootage} sq ft` : "—"],
    ["Rooms", i.rooms.length ? i.rooms.map(pretty).join(", ") : "—"],
    ["Timeline", pretty(i.timeline)],
    ["Species interest", i.species.length ? i.species.map(pretty).join(", ") : "—"],
    ["Pattern", i.pattern ? pretty(i.pattern) : "—"],
    ["Finish", i.finish ? pretty(i.finish) : "—"],
    ["City", i.city ?? "—"],
    ["Message", i.notes ?? "—"],
    ["Lead rating", rating],
  ];
  const sample = i.estimate?.isSample ? " (sample pricing)" : "";
  const range = i.estimate ? `${money(i.estimate.min)} — ${money(i.estimate.max)}` : "Needs a manual quote";
  const basis = [i.squareFootage ? `${i.squareFootage} sq ft` : null, pretty(i.projectType).toLowerCase()].filter(Boolean).join(" · ");
  const when = i.submittedAt.toLocaleString(LOCALE, { timeZone: TZ, dateStyle: "medium", timeStyle: "short" });
  const contactPref = i.preferredContact ? pretty(i.preferredContact).toLowerCase() : "not specified";

  const subject = `New lead: ${i.name} · ${i.estimate ? range : "needs quote"}`;
  const html = shell(co, `
<p style="font-size:20px;margin:0 0 4px;font-family:Georgia,serif"><b>New lead from the ${esc(co.shortName)} website</b></p>
<p style="margin:0 0 16px;font-size:12px;color:#8a7b6c">Submitted ${esc(when)}</p>
<table style="width:100%;border-collapse:collapse;font-size:14px">
${rows
  .map(
    ([k, v]) =>
      `<tr><td style="padding:9px 0;color:#8a7b6c;width:130px;vertical-align:top;border-bottom:1px solid #eee6d8">${k}</td><td style="padding:9px 0;border-bottom:1px solid #eee6d8"><b>${esc(v)}</b></td></tr>`,
  )
  .join("")}
</table>
<div style="background:${co.colors.primary};border-radius:10px;padding:18px 20px;margin:20px 0 14px">
<div style="font-size:11px;letter-spacing:2px;color:${co.colors.highlight}">ESTIMATED PROJECT VALUE${esc(sample.toUpperCase())}</div>
<div style="font-size:28px;color:${co.colors.background};margin:6px 0;font-family:Georgia,serif"><b>${esc(range)}</b></div>
<div style="font-size:12px;color:#a89888">${i.estimate ? `Based on ${esc(basis)}` : "Not enough information to price automatically"}</div>
</div>
<p style="font-size:14px;margin:0 0 16px"><b>Preferred contact:</b> ${esc(contactPref)}</p>
<p style="margin:0"><a href="${esc(i.dashboardUrl)}" style="display:inline-block;background:${co.colors.highlight};color:${co.colors.primary};padding:11px 22px;border-radius:8px;text-decoration:none;font-weight:bold">Open in dashboard</a></p>`);
  const text = `New lead from the ${co.shortName} website (${when})\n\n${rows.map(([k, v]) => `${k}: ${v}`).join("\n")}\n\nEstimated project value${sample}: ${range}${i.estimate ? ` (based on ${basis})` : ""}\nPreferred contact: ${contactPref}\n\nDashboard: ${i.dashboardUrl}`;
  return { subject, html, text };
}

export function consultationConfirmationEmail(
  co: Company,
  i: {
    firstName: string;
    startAt: Date;
    endAt: Date;
    timeZone: string;
    address?: string | null;
    calendar?: { google: string; outlook: string };
  },
) {
  const dateLong = i.startAt.toLocaleDateString(LOCALE, {
    timeZone: i.timeZone,
    weekday: "long",
    month: "long",
    day: "numeric",
    year: "numeric",
  });
  const time = (d: Date) => d.toLocaleTimeString(LOCALE, { timeZone: i.timeZone, hour: "numeric", minute: "2-digit" });
  const tz = i.timeZone.split("/").pop()?.replace("_", " ") ?? "";
  const timeRange = `${time(i.startAt)} to ${time(i.endAt)} (${tz} time)`;
  const subject = `Your consultation is confirmed: ${i.startAt.toLocaleDateString(LOCALE, { timeZone: i.timeZone, weekday: "long", month: "long", day: "numeric" })}`;

  const row = (k: string, v: string) =>
    `<tr><td style="padding:8px 0;color:#8a7b6c;font-size:12px;letter-spacing:1px;text-transform:uppercase;width:90px;vertical-align:top">${k}</td><td style="padding:8px 0;font-size:15px"><b>${esc(v)}</b></td></tr>`;
  const calButton = (href: string, text: string) =>
    `<a href="${esc(href)}" style="display:inline-block;margin:0 8px 8px 0;border:1px solid ${co.colors.accent};color:${co.colors.primary};padding:9px 16px;border-radius:8px;text-decoration:none;font-size:14px">${text}</a>`;

  const html = shell(co, `
<p style="margin:0 0 4px;font-size:11px;letter-spacing:3px;text-transform:uppercase;color:${co.colors.accent}">Consultation confirmed</p>
<p style="margin:0 0 16px;font-size:24px;font-family:Georgia,serif">Hi ${esc(i.firstName)}, we&#39;ll see you soon.</p>
<p style="margin:0 0 16px">Your free consultation with ${esc(co.name)} is booked. Here are the details:</p>
<table style="width:100%;border-collapse:collapse;border-top:1px solid #e8dfd0;border-bottom:1px solid #e8dfd0;margin:0 0 20px">
${row("Date", dateLong)}${row("Time", timeRange)}${i.address ? row("Where", i.address) : ""}
</table>
${i.calendar ? `<p style="margin:0 0 8px;font-size:13px;color:#8a7b6c">Add it to your calendar</p><div style="margin:0 0 20px">${calButton(i.calendar.google, "Google Calendar")}${calButton(i.calendar.outlook, "Outlook")}<span style="font-size:13px;color:#8a7b6c">or open the attached invite (.ics) for Apple Calendar.</span></div>` : ""}
<p style="margin:0 0 6px"><b>What to expect</b></p>
<p style="margin:0 0 16px;color:#5a4d42">We&#39;ll look at the space, talk through your options, and give you an accurate quote. There is no cost or obligation.</p>
<p style="margin:0 0 16px;color:#5a4d42">Need to change the time? Just reply to this email and we&#39;ll sort it out.</p>
<p style="margin:18px 0 0;color:#5a4d42">${esc(co.name)}</p>`);
  const text =
    `Hi ${i.firstName},\n\nYour free consultation with ${co.name} is confirmed.\n\n` +
    `Date: ${dateLong}\nTime: ${timeRange}\n${i.address ? `Where: ${i.address}\n` : ""}` +
    (i.calendar ? `\nAdd to calendar:\nGoogle: ${i.calendar.google}\nOutlook: ${i.calendar.outlook}\nOr open the attached invite (.ics).\n` : "") +
    `\nWhat to expect: we'll look at the space, talk through your options and give you an accurate quote. There is no cost or obligation.\n\nNeed to change the time? Just reply to this email.\n\n${co.name}`;
  return { subject, html, text };
}

export type DraftNotice = { who: string; about: string; preview: string; url: string };

// To the owner (decision AI-3): replies the AI has drafted for leads and customers, waiting for approval. Several at once
// arrive as one email. Nothing here is sent to a customer.
export function ownerDraftsEmail(co: Company, items: DraftNotice[], inboxUrl: string) {
  const subject =
    items.length === 1 ? `Reply ready to approve: ${items[0].who}` : `${items.length} replies ready to approve`;
  const list = items
    .map(
      (i) => `<div style="border:1px solid #e8dfd0;border-radius:10px;padding:12px 14px;margin:0 0 12px">
<p style="margin:0 0 4px"><b>${esc(i.who)}</b></p>
<p style="margin:0 0 8px;color:#5a4d42;font-size:14px">${esc(i.about)}</p>
<p style="margin:0 0 10px;color:#8a7b6c;font-size:13px;font-style:italic">“${esc(i.preview)}”</p>
<a href="${esc(i.url)}" style="display:inline-block;background:${co.colors.primary};color:${co.colors.background};padding:9px 18px;border-radius:8px;text-decoration:none;font-size:14px">Open and approve</a>
</div>`,
    )
    .join("");
  const html = shell(co, `
<p style="margin:0 0 14px">${items.length === 1 ? "A customer is waiting. The reply is drafted; check it and send." : "Customers are waiting. The replies are drafted; check them and send."}</p>
${list}
<p style="margin:14px 0 0;font-size:13px;color:#8a7b6c">Nothing is sent until you approve it. <a href="${esc(inboxUrl)}" style="color:${co.colors.accent}">Open the Inbox</a></p>`);
  const text =
    `${items.length === 1 ? "A reply is ready to approve." : `${items.length} replies are ready to approve.`} Nothing is sent until you approve it.\n\n` +
    items.map((i) => `${i.who}: ${i.about}\n"${i.preview}"\nOpen and approve: ${i.url}`).join("\n\n");
  return { subject, html, text };
}

// An invitation to join the company's dashboard. The link signs them in once so they can set their own password.
export function teamInviteEmail(co: Company, i: { name: string; inviter: string; url: string }) {
  const subject = `${i.inviter} invited you to the ${co.shortName} dashboard`;
  const html = shell(co, `
<p>Hi ${esc(i.name.split(/\s+/)[0] || i.name)},</p>
<p>${esc(i.inviter)} has added you to the ${esc(co.name)} dashboard, where the team handles leads, emails and agreements.</p>
${button(co, i.url, "Accept and set your password")}
<p style="color:#8a7b6c;font-size:13px">The link works once and expires after a while. If it has stopped working, ask ${esc(i.inviter)} to send a new one.</p>`);
  const text = `Hi ${i.name},\n\n${i.inviter} has added you to the ${co.name} dashboard.\n\nAccept and set your password: ${i.url}\n\nThe link works once and expires after a while. If it has stopped working, ask ${i.inviter} to send a new one.`;
  return { subject, html, text };
}

// A one-to-one email written by staff: plain paragraphs in the brand frame, with a signature.
// Optional buttons (for example "Review and sign") appear after the message, and as links in the plain-text version.
export function plainEmail(co: Company, args: { subject: string; body: string; signature: string; actions?: { label: string; url: string }[] }) {
  const paragraphs = args.body
    .split(/\n{2,}/)
    .map((p) => `<p style="margin:0 0 14px">${esc(p).replace(/\n/g, "<br>")}</p>`)
    .join("");
  const actions = args.actions ?? [];
  const buttons = actions.map((a) => button(co, a.url, esc(a.label))).join("");
  const sig = esc(args.signature).replace(/\n/g, "<br>");
  const html = shell(co, `${paragraphs}${buttons}<p style="margin:18px 0 0;color:#5a4d42">${sig}</p>`);
  const text = `${args.body}${actions.length ? `\n\n${actions.map((a) => `${a.label}: ${a.url}`).join("\n")}` : ""}\n\n${args.signature}`;
  return { subject: args.subject, html, text };
}
