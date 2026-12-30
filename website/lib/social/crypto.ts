import "server-only";

import { createCipheriv, createDecipheriv, createHash, hkdfSync, randomBytes } from "node:crypto";

/**
 * Tokens at rest. AES-256-GCM, with the owner bound in as associated data so a
 * sealed value copied onto another person's row does not open.
 *
 * `SOCIAL_TOKEN_SECRET` keeps these keys apart from sign-in; without it the key
 * is derived from `AUTH_SECRET`. Changing either makes every stored token
 * unreadable, which people see as "connect this channel again".
 */
function key() {
  const secret = process.env.SOCIAL_TOKEN_SECRET?.trim() || process.env.AUTH_SECRET?.trim();
  if (!secret) throw new Error("SOCIAL_NOT_CONFIGURED:SOCIAL_TOKEN_SECRET");
  return Buffer.from(hkdfSync("sha256", secret, "filmstudio-social", "token-encryption-v1", 32));
}

export function seal(value: string, context: string) {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key(), iv);
  cipher.setAAD(Buffer.from(context));
  const body = Buffer.concat([cipher.update(value, "utf8"), cipher.final()]);
  return ["v1", iv.toString("base64url"), cipher.getAuthTag().toString("base64url"), body.toString("base64url")].join(".");
}

export function unseal(sealed: string, context: string) {
  const [version, iv, tag, body] = sealed.split(".");
  if (version !== "v1" || !iv || !tag || body === undefined) throw new Error("SOCIAL_TOKEN_UNREADABLE");
  try {
    const decipher = createDecipheriv("aes-256-gcm", key(), Buffer.from(iv, "base64url"), { authTagLength: 16 });
    decipher.setAAD(Buffer.from(context));
    decipher.setAuthTag(Buffer.from(tag, "base64url"));
    return Buffer.concat([decipher.update(Buffer.from(body, "base64url")), decipher.final()]).toString("utf8");
  } catch (cause) {
    if (cause instanceof Error && cause.message.startsWith("SOCIAL_NOT_CONFIGURED")) throw cause;
    throw new Error("SOCIAL_TOKEN_UNREADABLE");
  }
}

export function randomToken() {
  return randomBytes(32).toString("base64url");
}

/** For values that are only ever compared: OAuth state, one-time tickets, PKCE. */
export function digest(value: string) {
  return createHash("sha256").update(value).digest("base64url");
}
