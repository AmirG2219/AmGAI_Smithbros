// Loads one client's setup folder into that client's database. Safe to run again: it updates in place.
//
//   npx tsx --env-file=.env.local scripts/setup-client.ts ../../clients/<client>
//
// The folder holds client.json (company profile, optional AI playbook changes, deployment settings) and logo.png or logo.jpg.
// It writes the "company" setting and uploads the logo to the public "brand" bucket, using the database in
// NEXT_PUBLIC_SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY. Then it lists the deployment settings to put in the host.
import { readFileSync, existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { createClient } from "@supabase/supabase-js";
import { DEFAULT_PLAYBOOK, STAGES, parsePlaybook } from "../src/lib/assistant/playbook";
import { parseCompany } from "../src/lib/company";

async function main() {
  const dir = process.argv[2] ? resolve(process.argv[2]) : "";
  if (!dir || !existsSync(join(dir, "client.json"))) {
    console.error("Usage: npx tsx --env-file=.env.local scripts/setup-client.ts <folder with client.json>");
    process.exit(1);
  }
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("NEXT_PUBLIC_SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY must be set (use --env-file).");
  const db = createClient(url, key, { auth: { persistSession: false } });

  const cfg = JSON.parse(readFileSync(join(dir, "client.json"), "utf8")) as {
    company: Record<string, unknown>;
    playbook?: Record<string, string>; // optional: the next step per stage, where this client differs from the default
    deployment?: Record<string, string>;
  };
  console.log(`Database: ${new URL(url).host}`);

  // 1. Logo, if the folder has one.
  const logo = ["logo.png", "logo.jpg", "logo.jpeg"].find((f) => existsSync(join(dir, f)));
  let logoPath: string | null = null;
  if (logo) {
    const type = logo.endsWith(".png") ? "image/png" : "image/jpeg";
    const up = await db.storage.from("brand").upload(logo, readFileSync(join(dir, logo)), { contentType: type, upsert: true });
    if (up.error) throw new Error(`Logo upload failed: ${up.error.message}. Has the brand bucket migration been applied?`);
    logoPath = logo;
    console.log(`✓ Logo uploaded (${logo})`);
  } else console.log("• No logo in the folder; the company name is shown instead.");

  // 2. Company profile, checked with the same rules the app uses to read it.
  const value = { ...cfg.company, logo_path: logoPath };
  const company = parseCompany(value);
  if (!company) throw new Error('client.json "company" needs at least a name and a description.');
  const { error } = await db.from("settings").upsert({ key: "company", value, schema_version: 1 }, { onConflict: "key" });
  if (error) throw new Error(`Saving the company profile failed: ${error.message}`);
  console.log(`✓ Company profile saved: ${company.name}, ${company.description}`);

  // 3. The AI's next step per stage: the client's changes over the default. Without changes, the default applies.
  if (cfg.playbook) {
    const unknown = Object.keys(cfg.playbook).filter((k) => !(STAGES as readonly string[]).includes(k));
    if (unknown.length) throw new Error(`client.json "playbook" has unknown stages: ${unknown.join(", ")}. Known: ${STAGES.join(", ")}`);
    const playbook = parsePlaybook(cfg.playbook);
    const { error: pe } = await db.from("settings").upsert({ key: "ai_playbook", value: playbook, schema_version: 1 }, { onConflict: "key" });
    if (pe) throw new Error(`Saving the AI playbook failed: ${pe.message}`);
    const changed = STAGES.filter((s) => playbook[s] !== DEFAULT_PLAYBOOK[s]);
    console.log(`✓ AI playbook saved (${changed.length ? `custom steps: ${changed.join(", ")}` : "default steps"})`);
  } else console.log("• AI playbook: default steps");

  // 4. What the host (Vercel, or .env.local for development) must have for this client.
  const env = cfg.deployment ?? {};
  if (Object.keys(env).length) {
    console.log("\nSet these in the client's deployment settings:");
    for (const [k, v] of Object.entries(env)) console.log(`  ${k}=${v}${process.env[k] === v ? "   (already set here)" : ""}`);
  }
}

main().catch((e) => {
  console.error(`✗ ${e instanceof Error ? e.message : e}`);
  process.exit(1);
});
