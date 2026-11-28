import { emailEnabled } from "./resend";

// Where customers' replies to our emails should go: the monitored company inbox, from the INBOX_ADDRESS setting.
// Nothing is guessed. Missing or malformed, no Reply-To is set (replies then go to the sending address) and that is logged once.
const VALID = /^[^\s@<>,;]+@[^\s@<>,;]+\.[^\s@<>,;]+$/;

let warned = false;

export function replyToAddress(env: Record<string, string | undefined> = process.env): string | undefined {
  const raw = (env.INBOX_ADDRESS ?? "").trim().toLowerCase();
  if (VALID.test(raw)) return raw;
  if (!warned) {
    warned = true;
    console.warn(
      raw
        ? "[email] INBOX_ADDRESS is not a valid email address, so outgoing emails have no Reply-To."
        : "[email] INBOX_ADDRESS is not set, so outgoing emails have no Reply-To and customer replies will not reach the company inbox.",
    );
  }
  return undefined;
}

// Threading: our emails ask for replies at inbox+c-<conversation id>@domain. Gmail delivers that to the inbox as usual,
// and the address on the customer's reply tells us exactly which conversation it continues.
const TOKEN = /^([^+@\s]+)\+c-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})@([^@\s]+)$/i;

export function threadReplyTo(address: string, conversationId: string): string {
  const at = address.lastIndexOf("@");
  if (at < 1 || address.slice(0, at).includes("+")) return address; // already sub-addressed: leave it alone
  return `${address.slice(0, at)}+c-${conversationId}${address.slice(at)}`;
}

// The conversation a reply was addressed to, if any recipient is our inbox with a thread token.
export function conversationFromRecipients(recipients: string[], env: Record<string, string | undefined> = process.env): string | null {
  const inbox = (env.INBOX_ADDRESS ?? "").trim().toLowerCase();
  if (!VALID.test(inbox)) return null;
  for (const r of recipients) {
    const m = TOKEN.exec(r.trim().toLowerCase());
    if (m && `${m[1]}@${m[3]}` === inbox) return m[2];
  }
  return null;
}

export const replyToConfigured =(env: Record<string, string | undefined> = process.env) => VALID.test((env.INBOX_ADDRESS ?? "").trim());

// Customer-facing email expects replies, so it may only go out when sending is on AND replies have somewhere monitored to land.
export const customerEmailReady = (env: Record<string, string | undefined> = process.env) => emailEnabled() && replyToConfigured(env);
