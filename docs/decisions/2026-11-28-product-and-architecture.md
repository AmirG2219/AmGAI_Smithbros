# Product and architecture decisions (2026-11-28)

Outcome of a grilling session on what we sell, the dashboard, the database and the backend.
Smith Bros Floors is the first client; the same system will later be sold to other companies.

## The product

| # | Decision | Why |
|---|---|---|
| 1 | **The core is lead to signed job:** website lead form, instant estimate, self-booking, follow-ups for people who have not booked, then an agreement delivered and signed with little work. | Clients buy one result, not four tools. It can be measured (response time, booking rate), which gives case-study numbers. |
| 2 | **Customers sign agreements online**, built into the system (no DocuSign): an emailed link to a review-and-sign page, a typed name and "I agree", a record of the time, IP address and a hash of the PDF, a signature page stamped on the PDF, copies to both sides, and the status set to Signed automatically. Uploading a paper copy stays as a fallback. | It removes the biggest manual step and costs nothing per document. The client's lawyer should confirm it suits their contracts. |
| 4 | **Target market: project-based home-improvement contractors** (flooring, painting, tiling, roofing, decks, landscaping, renovations). Not emergency trades and not recurring services. | The estimate generalizes to quantity × rates for the chosen options × multipliers, with a minimum charge. The widget questions become per-client config. |
| 5 | **Marketing emails are parked** (no UI, not sold; existing code and tables stay dormant). **The lead form records consent now:** an unticked checkbox, plus the time, the exact wording and the source. | CASL risk. Marketing comes back later as a paid add-on with a list that can legally be emailed. Service follow-ups about the lead's own inquiry stay in the core. |
| 6 | **The Inbox is core, with two limits:** Gmail / Google Workspace only (Outlook only when a paying client needs it), and email from leads and customers comes first. | It serves "every lead answered", and it should not become a general email client. |
| 10 | **The dashboard home keeps its to-do layout and adds a "This month" results strip:** average first-response time, lead → booked %, consultation → signed %, value of signed jobs, each compared with last month. | It shows the system is working, which keeps clients and sells the next one. Every number comes from data the system already records. |
| 17 | **Pricing: a setup fee plus $500–700 a month.** Extra capabilities are paid add-ons. No per-lead fees. Smith Bros is a discounted founding client in exchange for a testimonial, permission to share their results numbers, and feedback. | Running cost is about $50–90 a month per client, so the margin is about 85–90%. Exact numbers still to work out (founder-pricing / founder-cfo). |

## Architecture

| # | Decision | Why |
|---|---|---|
| 3 | **One copy per client:** the same code, a separate deployment and Supabase database per client, with branding, pricing and settings from config. Requires **the whole schema in repo migrations** (the original 26 tables are not there yet) and removing the 23 hard-coded "Smith Bros" mentions. | Full data separation, no rewrite of tables or row security, and per-client customization. Revisit a shared system at dozens of clients. |
| 7 | **One n8n account owned by us, used only for Gmail in and out,** with a separate set of workflows, credential and secret per client. **Daily booking reminders move to Vercel Cron.** Saved execution data for successful runs is turned off. | Gmail read and send is a restricted Google permission, and n8n's approved connection avoids Google's verification and yearly security assessment. Turning off saved execution data keeps client email out of n8n. |
| 8 | **Merge the two email systems** (`conversations`/`messages`/`message_deliveries` for outgoing mail, `inbox_emails`/`email_drafts` for incoming) into one thread + message model, with both directions, AI triage fields, draft/approved state, and delivery attempts and attachments as child tables. **Done before go-live.** | One lead's conversation was split across two places. With only test data now, this is the cheapest moment to merge. |
| 9 | **Drop `outbox_jobs`, `job_runs` and `inbound_webhook_events`.** Keep the campaign tables dormant and the consent tables in use. **Rule: a table goes into the baseline only if a feature we sell uses it.** | All three were empty and unused. Schedules go to Vercel Cron, repeat sends are blocked by `idempotency_key`, and webhook duplicates are handled by unique external IDs. Migration: `supabase/migrations/20261128120000_drop_unused_outbox_and_webhook_tables.sql`. |
| 11 | **Who changes what.** *We set up* (per-client setup file + script): branding, widget questions, agreement templates, integrations. *The client changes in Settings:* pricing rates and minimum charge, email signature, FAQs, reply style, team members. | Things that change often are self-serve. Things that can break the system or create legal risk stay with us. |
| 12 | **Two roles: Owner** (everything, including pricing, team, settings and results) **and Staff** (leads, inbox, agreements, clients, consultations). No field-crew logins. | It's the minimum a real business needs, and it builds on `app_users`. |
| 13 | **Calendly on a paid plan** (about $10–12 a month) is a client requirement, with the cost built into our fee. The booking provider sits behind one small adapter in the code. | Only paid plans send the webhooks that mark a lead Booked and stop reminders. A booking system of our own is weeks of work. |
| 14 | **We own the Vercel (Pro) and Supabase (Pro, one organization) accounts.** Each client is a separate project. The contract states that the client owns their customer data and gets a full export if they leave. | Updates go out from one place, and the service is a subscription. The free Supabase plan pauses when idle and has no backups. |
| 15 | **Customer-facing screens (widget, emails, PDFs, signing page) use the client's full branding. The dashboard uses our own design,** described in a `DESIGN.md` (linear.app and mercury from awesome-design-md as references), with only the client's logo and one accent colour swapped in. | The dashboard is designed once for every client. The walnut look moves into the Smith Bros brand settings. |
| 16 | **Our OpenAI account, with one key and a monthly spending limit per client.** The client supplies their own key only if they insist. | Small cost included in the fee, easier onboarding, usage visible per client. |

## Build order (18)

1. Baseline migration in the repo (the full schema, without the dropped tables).
2. Merge the email systems.
3. Per-client config: remove hard-coded Smith Bros, move brand, widget questions and pricing into settings, setup script.
4. Roles: Owner and Staff.
5. Online signing.
6. Consent on the lead form; reminders moved to Vercel Cron (then retire `n8n/workflows/daily-lead-booking-reminders.json`).
7. Dashboard redesign: DESIGN.md, results strip, new look.
8. Smith Bros go-live: Vercel, paid Calendly, n8n Gmail, Resend, demo mode off.

## Open items

- Exact setup fee and monthly price (founder-pricing / founder-cfo).
- A product name for the system.
- Paul's lawyer to review the agreement wording and online signing.
