import { PDFDocument, StandardFonts, rgb, type PDFFont, type RGB } from "pdf-lib";
import { LOCALE, TZ } from "@/lib/region";

// Appends an "Electronic signature record" page to the exact PDF the customer reviewed. The original pages are
// copied unchanged; the record states who signed, when, from where, and the fingerprint of the original file.
export type SignatureRecord = {
  documentName: string;
  companyName: string;
  signerName: string;
  signerEmail: string;
  signedAt: Date;
  ip: string | null;
  userAgent: string | null;
  originalSha256: string;
  requestId: string;
  consentText: string;
};

const W = 612;
const H = 792;
const M = 56;

// pdf-lib's standard fonts only cover WinAnsi; anything else is replaced so the page always renders.
const safe = (s: string) => s.replace(/[^\x20-\x7E -ÿ]/g, "?");

export async function appendSignaturePage(original: Uint8Array, r: SignatureRecord): Promise<Uint8Array> {
  const pdf = await PDFDocument.load(original);
  const serif = await pdf.embedFont(StandardFonts.TimesRoman);
  const script = await pdf.embedFont(StandardFonts.TimesRomanItalic);
  const sans = await pdf.embedFont(StandardFonts.Helvetica);
  const bold = await pdf.embedFont(StandardFonts.HelveticaBold);
  const page = pdf.addPage([W, H]);
  const ink = rgb(0.13, 0.1, 0.09);
  const muted = rgb(0.45, 0.4, 0.36);
  let y = H - M;

  const wrap = (text: string, size: number, font = sans, width = W - 2 * M) => {
    const out: string[] = [];
    let line = "";
    for (const word of safe(text).split(/\s+/)) {
      const next = line ? `${line} ${word}` : word;
      if (font.widthOfTextAtSize(next, size) > width && line) {
        out.push(line);
        line = word;
      } else line = next;
    }
    if (line) out.push(line);
    return out;
  };

  // Draws wrapped text line by line and moves down the page.
  const lines = (text: string, size: number, font: PDFFont, color: RGB, gap: number) => {
    for (const l of wrap(text, size, font)) {
      page.drawText(l, { x: M, y, size, font, color });
      y -= gap;
    }
  };

  page.drawText("Electronic signature record", { x: M, y, size: 18, font: bold, color: ink });
  y -= 22;
  lines(`This page was added when the document above was signed online. It forms part of the signed ${r.documentName}.`, 10, sans, muted, 14);
  y -= 18;

  page.drawText(safe(r.signerName), { x: M, y, size: 28, font: script, color: ink });
  y -= 10;
  page.drawLine({ start: { x: M, y }, end: { x: M + 300, y }, thickness: 0.8, color: muted });
  y -= 14;
  page.drawText("Signature (typed name)", { x: M, y, size: 9, font: sans, color: muted });
  y -= 30;

  const local = r.signedAt.toLocaleString(LOCALE, { timeZone: TZ, dateStyle: "long", timeStyle: "long" });
  const rows: [string, string][] = [
    ["Document", r.documentName],
    ["Company", r.companyName],
    ["Signed by", r.signerName],
    ["Signer's email", r.signerEmail],
    ["Signed at", `${local} (${r.signedAt.toISOString()} UTC)`],
    ["IP address", r.ip ?? "not available"],
    ["Browser", r.userAgent ? r.userAgent.slice(0, 220) : "not available"],
    ["Original document fingerprint (SHA-256)", r.originalSha256],
    ["Signing reference", r.requestId],
  ];
  for (const [k, v] of rows) {
    page.drawText(k, { x: M, y, size: 9, font: bold, color: muted });
    y -= 13;
    lines(v, 10, sans, ink, 13);
    y -= 8;
  }
  y -= 6;
  page.drawText("What the signer agreed to", { x: M, y, size: 9, font: bold, color: muted });
  y -= 13;
  lines(r.consentText, 10, serif, ink, 13);
  y -= 14;
  lines("The fingerprint identifies the exact file that was shown to the signer. Changing even one character of that file changes its fingerprint.", 8.5, sans, muted, 11);

  return pdf.save();
}
