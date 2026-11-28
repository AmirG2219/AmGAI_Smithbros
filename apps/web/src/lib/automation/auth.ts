import { timingSafeEqual } from "node:crypto";

const same = (got: string, expected: string) => {
  const a = Buffer.from(got);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
};

// n8n (or a manual run) calls the automation endpoints with the same shared secret it uses for inbound email.
export function automationAuthorized(req: Request) {
  const expected = process.env.INBOUND_WEBHOOK_SECRET;
  if (!expected || expected.length < 16) return false; // refuse to run with a weak or missing secret
  return same(req.headers.get("x-webhook-secret") ?? "", expected);
}

// Vercel Cron calls with "Authorization: Bearer <CRON_SECRET>" (set CRON_SECRET in the project; Vercel adds the header).
export function cronAuthorized(req: Request) {
  const expected = process.env.CRON_SECRET;
  if (!expected || expected.length < 16) return false;
  return same(req.headers.get("authorization") ?? "", `Bearer ${expected}`);
}
