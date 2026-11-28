import type { SupabaseClient } from "@supabase/supabase-js";
import { createAdminClient } from "@/lib/supabase/admin";

// The client's company profile: who the emails, PDFs, AI drafts and screens speak for. It lives in this client's own
// database (settings key "company", written by the setup script), so one version of the code serves every client.

export type Company = {
  name: string; // full business name, e.g. "Acme Floors Ltd"
  shortName: string; // e.g. "Acme"
  description: string; // what the business is, for AI instructions, e.g. "a hardwood flooring company"
  city: string;
  region: string; // province or state
  phone: string | null;
  website: string | null;
  logoPath: string | null; // file in the public "brand" storage bucket (PNG or JPEG, so PDFs can use it too)
  colors: { primary: string; background: string; accent: string; highlight: string };
};

const HEX = /^#[0-9a-f]{6}$/i;
const text = (v: unknown, max: number) => (typeof v === "string" && v.trim() ? v.trim().slice(0, max) : null);

// Shown when the profile is missing or invalid, so the gap is obvious instead of another company's name appearing.
export const PLACEHOLDER_COMPANY: Company = {
  name: "Your Company",
  shortName: "Your Company",
  description: "a home-improvement contractor",
  city: "",
  region: "",
  phone: null,
  website: null,
  logoPath: null,
  colors: { primary: "#211a16", background: "#f5f0e8", accent: "#a87d53", highlight: "#d19b38" },
};

export function parseCompany(v: unknown): Company | null {
  if (!v || typeof v !== "object") return null;
  const o = v as Record<string, unknown>;
  const c = (o.colors ?? {}) as Record<string, unknown>;
  const name = text(o.name, 120);
  const description = text(o.description, 200);
  if (!name || !description) return null;
  const color = (k: keyof Company["colors"]) => (typeof c[k] === "string" && HEX.test(c[k] as string) ? (c[k] as string).toLowerCase() : PLACEHOLDER_COMPANY.colors[k]);
  const logo = text(o.logo_path, 200);
  return {
    name,
    shortName: text(o.short_name, 60) ?? name,
    description,
    city: text(o.city, 80) ?? "",
    region: text(o.region, 80) ?? "",
    phone: text(o.phone, 40),
    website: text(o.website, 200),
    logoPath: logo && /^[\w./-]+\.(png|jpe?g)$/i.test(logo) && !logo.includes("..") ? logo : null,
    colors: { primary: color("primary"), background: color("background"), accent: color("accent"), highlight: color("highlight") },
  };
}

// "Halifax, Nova Scotia", or "" when unknown.
export const location = (c: Company) => [c.city, c.region].filter(Boolean).join(", ");

// One sentence for AI instructions, e.g. "Acme Floors Ltd, a hardwood flooring company in Halifax, Nova Scotia".
export const companyIntro = (c: Company) => `${c.name}, ${c.description}${location(c) ? ` in ${location(c)}` : ""}`;

// The public address of the logo, or null when there is none.
export function logoUrl(c: Company): string | null {
  const base = (process.env.NEXT_PUBLIC_SUPABASE_URL ?? "").replace(/\/$/, "");
  return c.logoPath && base ? `${base}/storage/v1/object/public/brand/${c.logoPath}` : null;
}

// Cached for a minute per server instance: the profile changes rarely, and it is read on most requests.
let cache: { at: number; value: Company } | null = null;
let warned = false;
const TTL_MS = 60_000;

export async function getCompany(db?: SupabaseClient): Promise<Company> {
  if (cache && Date.now() - cache.at < TTL_MS) return cache.value;
  let value: Company | null = null;
  try {
    const { data } = await (db ?? createAdminClient()).from("settings").select("value").eq("key", "company").maybeSingle();
    value = parseCompany(data?.value);
  } catch (e) {
    console.error("[company] could not load the company profile:", e);
  }
  if (!value) {
    if (!warned) console.warn('[company] settings "company" is missing or invalid; using placeholder details. Run the client setup script.');
    warned = true;
    return PLACEHOLDER_COMPANY; // not cached, so a fixed profile shows up straight away
  }
  cache = { at: Date.now(), value };
  return value;
}

// The logo's bytes, for PDFs. Null when there is no logo or it cannot be read.
export async function logoBytes(c: Company): Promise<{ bytes: Uint8Array; type: "png" | "jpg" } | null> {
  if (!c.logoPath) return null;
  try {
    const { data, error } = await createAdminClient().storage.from("brand").download(c.logoPath);
    if (error || !data) return null;
    return { bytes: new Uint8Array(await data.arrayBuffer()), type: /\.png$/i.test(c.logoPath) ? "png" : "jpg" };
  } catch {
    return null;
  }
}
