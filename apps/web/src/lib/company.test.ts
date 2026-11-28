import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { PLACEHOLDER_COMPANY, companyIntro, parseCompany, type Company } from "./company";
import { acknowledgmentEmail, bookingReminderEmail, consultationConfirmationEmail, customerEstimateEmail, plainEmail, staffAlertEmail } from "./email/templates";
import { icsFile } from "./email/calendar";

const acme: Company = {
  ...PLACEHOLDER_COMPANY,
  name: "Acme Painting Co",
  shortName: "Acme",
  description: "a residential painting company",
  city: "Halifax",
  region: "Nova Scotia",
  colors: { primary: "#102030", background: "#fafafa", accent: "#336699", highlight: "#ffcc00" },
};

test("a company profile is read from settings; missing or bad fields fall back safely", () => {
  const c = parseCompany({
    name: " Smith Bros Floors ",
    short_name: "Smith Bros",
    description: "a hardwood flooring company",
    city: "Calgary",
    region: "Alberta",
    logo_path: "logo.png",
    colors: { primary: "#211A16", accent: "not-a-colour" },
  });
  assert.ok(c);
  assert.equal(c.name, "Smith Bros Floors");
  assert.equal(c.colors.primary, "#211a16");
  assert.equal(c.colors.accent, PLACEHOLDER_COMPANY.colors.accent, "an invalid colour is ignored");
  assert.equal(companyIntro(c), "Smith Bros Floors, a hardwood flooring company in Calgary, Alberta");
  assert.equal(parseCompany({ name: "No description" }), null, "name and description are required");
  assert.equal(parseCompany({ name: "X", description: "y", logo_path: "../secret.png" })?.logoPath, null, "the logo path cannot leave the brand folder");
});

test("every customer and staff email speaks for the configured company, never another one", () => {
  const start = new Date("2026-12-01T17:00:00Z");
  const mails = [
    customerEstimateEmail(acme, { firstName: "Sam", projectType: "interior", material: "paint", squareFootage: 900, min: 2000, max: 3000, bookingUrl: "https://cal.example/b" }),
    acknowledgmentEmail(acme, { firstName: "Sam", bookingUrl: null }),
    bookingReminderEmail(acme, { firstName: "Sam", bookingUrl: "https://cal.example/b", reminder: 1 }),
    consultationConfirmationEmail(acme, { firstName: "Sam", startAt: start, endAt: start, timeZone: "America/Halifax" }),
    plainEmail(acme, { subject: "Hi", body: "Hello", signature: "Pat\nAcme Painting Co" }),
    staffAlertEmail(acme, {
      name: "Sam", email: "s@example.com", phone: null, city: null, projectType: "interior", squareFootage: null, timeline: "asap",
      rooms: [], species: [], pattern: null, finish: null, preferredContact: null, notes: null, score: null, classification: null,
      estimate: null, submittedAt: start, dashboardUrl: "https://app.example/leads/1",
    }),
  ];
  for (const m of mails) {
    const all = `${m.subject}\n${m.text}\n${m.html}`;
    assert.doesNotMatch(all, /smith|bros|calgary|alberta|flooring|hardwood/i, m.subject);
    assert.match(m.html, /#102030/, "the company's colours are used");
  }
  assert.match(mails[0].text, /Acme Painting Co/);
  assert.match(icsFile({ uid: "u1", start, end: start, title: "T", description: "D", location: null, organizer: "Acme Painting Co" }).toString(), /UID:u1@acmepaintingco/);
});

test("no application code names a specific client company, city or time zone", () => {
  const src = fileURLToPath(new URL("..", import.meta.url));
  const files: string[] = [];
  const walk = (dir: string) => {
    for (const name of readdirSync(dir)) {
      const p = join(dir, name);
      if (statSync(p).isDirectory()) walk(p);
      else if (/\.(ts|tsx)$/.test(name) && !/\.test\.ts$/.test(name)) files.push(p);
    }
  };
  walk(src);
  const offenders = files.filter((f) => /smith ?bros|calgary|america\/edmonton/i.test(readFileSync(f, "utf8")));
  assert.deepEqual(offenders.map((f) => f.slice(src.length)), []);
});
