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

## The AI's job (decided later on 2026-11-28)

| # | Decision | Why |
|---|---|---|
| AI-1 | **One mission for every AI job:** "Help [company] turn every inquiry into a booked consultation, and every consultation into a signed job: respond fast, always propose the next step, and never invent a fact." Email sorting serves "no lead or customer waits". Reply drafts and lead emails each end with the stage's next step. | Before, each job was told *how* to write but not *what the business is trying to achieve*, so drafts were polite but didn't move customers forward. |
| AI-2 | **The owner approves every AI reply for now.** Later, automatic sending can be earned **per type of email** once the record shows it (for example, 30 drafts of that type with fewer than 1 in 10 changed), switched on by the owner and reversible. **Never automatic:** prices, discounts, complaints, contract terms, unconfirmed dates. Fixed automatic emails (estimate, reminders, confirmations) are unchanged. | One wrong AI email about money can lose a job. Independence earned on real numbers is also a selling point. |
| AI-3 | **Drafts are written when the email arrives**, not when someone opens it. The **owner gets an email notification** (to their phone) for **leads and customers only**, bundled when several arrive together, with an "Open and approve" button. SMS is a possible paid option later. | Previously nothing was drafted until someone opened the Inbox, so a lead could wait. Email uses what's already built (Resend) and costs nothing extra. |
| AI-4 | **How the AI knows the customer's stage:** a reply to one of our emails uses that conversation's project (a certain link). A known customer's new email gives the AI their open projects as background, with "ask if unclear", and nothing is linked automatically. An unknown sender is treated as a possible new lead. Staff can link an email to a project with one click. | The AI needs the stage to propose the right next step, and this avoids guessing which project the email is about. |
| AI-5 | **A next-step playbook per stage**, editable per client in their setup folder: new → get details and book; estimate sent → book the consultation; consultation booked → confirm (time changes go to staff); site visit done → quote being prepared; final quote sent → get a yes; accepted → prepare for the agreement; agreement sent → get it signed (signing link); won → keep happy, later ask for a review or referral; lost → polite, door open. Money, discounts, complaints and contract terms always become a holding reply flagged for the owner. | It gives every reply a direction, and other trades can change the steps (for example, no site visit). |
| AI-6 | **Quality measure:** the share of AI drafts sent unchanged (data already kept in `email_drafts.ai_body_text` vs `body_text`), shown to the owner. | It proves the AI is improving, and it's the basis for earning automatic sending (AI-2). |

## Build order (18)

1. Baseline migration in the repo (the full schema, without the dropped tables).
2. Merge the email systems.
3. Per-client config: remove hard-coded Smith Bros, move brand, widget questions and pricing into settings, setup script.
   - Done: company profile, region settings, client folder and setup script (Smith Bros loaded).
   - **On hold (owner's choice):** configurable website form questions and estimate. The form stays flooring-specific until a client in another trade signs.
3b. AI upgrade (AI-1 to AI-6), moved up at the owner's request: mission, stage-aware drafts with the playbook, draft on arrival, owner notifications, quality measure. The signing link is added when step 5 lands.
4. Roles: Owner and Staff.
5. Online signing.
6. Consent on the lead form; reminders moved to Vercel Cron (then retire `n8n/workflows/daily-lead-booking-reminders.json`).
7. Dashboard redesign: DESIGN.md, results strip, new look.
8. Smith Bros go-live: Vercel, paid Calendly, n8n Gmail, Resend, demo mode off.

## Open items

- Exact setup fee and monthly price (founder-pricing / founder-cfo).
- A product name for the system.
- Paul's lawyer to review the agreement wording and online signing.
