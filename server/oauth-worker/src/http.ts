// Response helpers shared by the routes and the Durable Objects.

import { concat } from "./bytes.ts";

export function json(status: number, value: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "Content-Type": "application/json", ...headers },
  });
}

export function error(status: number, code: string, headers: Record<string, string> = {}): Response {
  return json(status, { error: code }, headers);
}

/**
 * The key an address is counted under by the per-address limit. An IPv4
 * address counts as itself. An IPv6 address counts as its /64: one customer
 * line is usually given a whole /64, so counting each of its addresses
 * apart would give one caller as many allowances as it cared to use.
 */
export function limiterKey(address: string | null): string {
  if (!address) return "unknown";
  if (!address.includes(":")) return address;
  // An IPv4 address written inside an IPv6 one counts as the IPv4 address.
  const mapped = /^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/i.exec(address);
  if (mapped) return mapped[1];
  const [head, tail, ...more] = address.toLowerCase().split("::");
  if (more.length > 0) return address;
  const left = head === "" ? [] : head.split(":");
  const right = tail === undefined || tail === "" ? [] : tail.split(":");
  // "::" stands for the groups left out; without it there must be all eight.
  const missing = 8 - left.length - right.length;
  if (tail === undefined ? missing !== 0 : missing < 1) return address;
  const groups = [...left, ...Array<string>(tail === undefined ? 0 : missing).fill("0"), ...right];
  if (groups.length !== 8 || !groups.every((group) => /^[0-9a-f]{1,4}$/.test(group))) return address;
  return `${groups.slice(0, 4).map((group) => group.replace(/^0+(?=.)/, "")).join(":")}::/64`;
}

/**
 * Whether a request carries the read key (`Authorization: Bearer …`): the
 * secret that lets its holder read what the service keeps about its use. With
 * no key configured, nobody may. Both are hashed before they are compared, so
 * the comparison tells nothing of the key's length or where a guess went wrong.
 */
export async function hasReadKey(request: Request, key: string | undefined): Promise<boolean> {
  if (!key || key === "off") return false;
  const sent = /^Bearer (.+)$/.exec(request.headers.get("Authorization") ?? "")?.[1];
  if (!sent) return false;
  const digest = async (text: string) => new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)));
  const [a, b] = await Promise.all([digest(sent), digest(key)]);
  let difference = 0;
  for (let i = 0; i < a.length; i++) difference |= a[i] ^ b[i];
  return difference === 0;
}

/** Requests here are small; anything bigger is refused before it is parsed. */
export const MAX_BODY_BYTES = 16 * 1024;

/**
 * The body's bytes, or nothing if it is bigger than `limit`. A body can come with no
 * length or a wrong one, so it is read a piece at a time and dropped as soon
 * as it passes the limit, never held whole first.
 */
export async function bodyBytes(request: Request, limit = MAX_BODY_BYTES): Promise<Uint8Array | undefined> {
  const declared = Number(request.headers.get("Content-Length") ?? "0");
  if (declared > limit) return undefined;
  if (!request.body) return new Uint8Array();
  const reader = request.body.getReader();
  const pieces: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > limit) {
      await reader.cancel();
      return undefined;
    }
    pieces.push(value);
  }
  return concat(...pieces);
}

/** A JSON object from bytes, or nothing if they aren't one. */
export function jsonObject(bytes: Uint8Array): Record<string, unknown> | undefined {
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  } catch {
    return undefined;
  }
  // JSON can be null, an array or a number; only an object has fields.
  return typeof value === "object" && value !== null && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
}
