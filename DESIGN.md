# DESIGN.md: Command Centre

How the product looks and feels. Coding agents and designers follow this when building any screen.
Decided 2026-11-28 (decision Q15 in `docs/decisions/2026-11-28-product-and-architecture.md`).

## Two worlds

| World | Screens | Whose look |
|---|---|---|
| **The dashboard** | Everything behind the login: Dashboard, Leads, Inbox, Agreements, Contacts, Team | **Ours.** The same calm, neutral product for every client. Only the client's **logo** and **one accent colour** change. |
| **Customer-facing** | Website estimate form, emails, the review-and-sign page, contract PDFs, unsubscribe | **The client's.** Their logo, all their colours, their name. Customers should feel they're dealing with the contractor, never with a software company. |

Customer-facing screens read the company profile (`lib/company.ts`) and use its colours inline. Dashboard screens use only the tokens below.

## Character

A quiet, precise work tool for a busy contractor: **calm, dense, fast**. It sits closer to a bank than to a marketing site.

- **Information first.** Lists, numbers and next actions are the content. Decoration never competes with them.
- **One accent, used sparingly:** the active nav item, links, focus rings, the current tab. Everything else is neutral.
- **Hierarchy without shadows.** Surfaces step up through background tone and 1px hairlines (the way Linear does it). Shadows only on things that float: menus, dialogs, the slide-in email panel.
- **Light by default, with a true dark theme.** Every token has both values.
- **Inspired by, not copied from:** Linear (density, surface ladder, hairlines, restrained accent) and Mercury (quiet premium feel, light weights, soft corners). No brand assets, fonts or exact palettes from either.

## Colour tokens

Defined in `apps/web/src/app/globals.css`, used as Tailwind classes (`bg-canvas`, `text-muted`, `border-line`, …).

| Token | Light | Dark | Use |
|---|---|---|---|
| `canvas` | `#f6f6f4` | `#111113` | Page background. Also the text colour on `strong` buttons. |
| `surface` | `#ffffff` | `#1b1b1e` | Inputs, list rows, raised areas inside cards |
| `card` | `#ffffff` | `#17171a` | Cards and panels |
| `line` | `#e6e4e0` | `#2b2b30` | 1px hairlines: card borders, dividers, input borders |
| `ink` | `#1b1b1a` | `#ececec` | Body text |
| `strong` | `#1b1b1a` | `#ececec` | Headings, primary button fill. It swaps with `canvas` in dark mode, so `bg-strong text-canvas` always works. |
| `subtle` | `#57534e` | `#b9b9c0` | Secondary text that must stay readable |
| `muted` | `#6f6b65` | `#9b9ba3` | Meta text: dates, counts, captions, eyebrows |
| `sidebar` / `sidebar-fg` | `#151517` / `#ececec` | `#0c0c0e` / `#ececec` | The navigation rail, dark in both themes |
| `accent` | client accent | client accent | Fills and indicators: active nav bar, selected tab underline, focus ring, progress |
| `accent-ink` | accent mixed 35% toward ink | accent mixed 35% toward white | **Text** in the accent colour (links, active labels). It's always readable, even for pale accents. |
| `highlight` | client highlight | client highlight | Rare emphasis on dark surfaces (the sidebar product label). Never for body text. |

**The client's colours enter in one place:** the app layout sets `--accent` and `--highlight` from the company profile. A client whose accent is unreadable as text is still fine, because text uses `accent-ink`.

**Status colours** keep Tailwind's semantic hues (emerald = done or signed, amber = waiting, sky = ready, violet = to review, red = problem), as soft tints with a darker label. A status is always a word as well as a colour.

## Type

- **One family for the dashboard:** DM Sans (`font-sans`). Headings use `font-display`, which is DM Sans in the dashboard at 600 weight with slightly tight tracking. On customer-facing pages `font-display` is the serif (Cormorant Garamond), which suits the warm, crafted feel trades customers expect.
- **Scale:** page title 26–28px · section title 18px · body 14–15px · meta 12–13px · eyebrow 11px uppercase with +0.16em tracking.
- **Numbers that matter** (results, counts, money) use tabular figures (`tabular-nums`) so they line up.
- Sentence case everywhere. No ALL CAPS except the eyebrow style.

## Space, shape, depth

- **4px base grid.** Card padding 16–20px; page gutters 16px (phone) to 24px (desktop); gaps between cards 16–20px.
- **Corners:** 8px for buttons and inputs, 12px for cards, 16px for large panels, pill only for status chips and avatar circles.
- **Depth:** flat cards with a `line` hairline. Hover means a hairline in `accent` and nothing more. Shadows only on menus, dialogs and the email panel.
- **Motion:** 150–250ms ease-out for page entry and panels. Always respect reduced motion.

## Components

- **Buttons.** Primary: `bg-strong text-canvas`, 8px corners, 8–10px × 14–16px padding, at most one per view area. Secondary: hairline border, `hover:bg-line/60`. Destructive actions live in menus and ask for confirmation.
- **Cards.** `bg-card border border-line rounded-xl`. Eyebrow title, then content. Cards never nest more than one level.
- **Lists** are rows with hairline dividers, not tables of boxes. The whole row is clickable when it opens something.
- **Stat tiles** (dashboard numbers): eyebrow label, a large tabular number, then one line of context ("vs last month"). Change is shown as an arrow, a word and the number, never as colour alone.
- **Status chips:** small pill, soft tint and a word ("Signed online", "Awaiting signature").
- **Empty states** say what will appear here and how it gets there, in one sentence.
- **Navigation:** dark sidebar rail with the client logo at the top. The active item gets the `accent` bar and `accent-ink`-on-dark label. Owner-only items are hidden from Staff.

## Writing

Plain, short and specific to the contractor's work: "Needs reply", "Awaiting signature", "Signed online". Name the next action ("Review and verify", "Send"). Never blame the user, and say what to do next.

## Do / Don't

**Do**
- Use tokens, never raw hex values, on dashboard screens.
- Keep one primary action per area.
- Show the number, then its meaning.
- Make every screen usable on a phone. Paul works from job sites.

**Don't**
- Use the client's full palette inside the dashboard (only logo + accent).
- Use the accent for body text, or `accent` (rather than `accent-ink`) for any text.
- Add gradients, glows, illustrations or decorative imagery.
- Introduce a second accent colour.
