import "server-only";

import type { SocialAccountRow } from "@/lib/db/schema";
import { digest, randomToken, seal, unseal } from "./crypto";
import { APP_CALLBACK_SCHEME, platformConfigured, type SocialPlatform } from "./platforms";
import * as repository from "./repository";
import * as youtube from "./youtube";

const SESSION_TTL_MS = 10 * 60_000;
/** Renew this long before expiry, so a token never runs out mid-request. */
const REFRESH_MARGIN_MS = 5 * 60_000;

function tokenContext(userId: string, platform: SocialPlatform, remoteAccountId: string) {
  return `account:${userId}:${platform}:${remoteAccountId}`;
}

/** Must match an address registered with the platform, letter for letter. */
export function callbackURL(request: Request, platform: SocialPlatform) {
  const origin = process.env.SOCIAL_OAUTH_ORIGIN?.trim().replace(/\/+$/, "") || new URL(request.url).origin;
  return `${origin}/api/oauth/${platform}/callback`;
}

export async function startSignIn(userId: string, platform: SocialPlatform, redirectUri: string) {
  if (!platformConfigured(platform)) throw new Error("SOCIAL_NOT_CONFIGURED:platform");
  const state = randomToken();
  const verifier = randomToken();
  const now = Date.now();
  await repository.insertOauthSession({
    stateHash: digest(state),
    userId,
    platform,
    redirectUri,
    verifierSealed: seal(verifier, `oauth:${digest(state)}`),
    createdAt: new Date(now),
    expiresAt: new Date(now + SESSION_TTL_MS),
  });
  return { state, url: youtube.authorizeURL({ state, codeChallenge: digest(verifier), redirectUri }) };
}

/** What the platform's redirect turns into: an address that wakes the app, never a token. */
export async function acceptCallback(platform: SocialPlatform, parameters: URLSearchParams) {
  const target = new URL(`${APP_CALLBACK_SCHEME}://oauth/${platform}`);
  const state = parameters.get("state") ?? "";
  const code = parameters.get("code") ?? "";
  target.searchParams.set("state", state.slice(0, 200));
  if (parameters.get("error") === "access_denied") {
    target.searchParams.set("error", "cancelled");
  } else if (!state || !code || code.length > 4000) {
    target.searchParams.set("error", "failed");
  } else {
    const ticket = randomToken();
    const stateHash = digest(state);
    const parked = await repository.parkOauthCode(stateHash, platform, seal(code, `oauth:${stateHash}`), digest(ticket));
    if (parked) target.searchParams.set("ticket", ticket);
    else target.searchParams.set("error", "expired");
  }
  return target.toString();
}

export async function finishSignIn(userId: string, platform: SocialPlatform, state: string, ticket: string) {
  const stateHash = digest(state);
  const session = await repository.takeOauthSession({ stateHash, ticketHash: digest(ticket), userId, platform });
  if (!session?.codeSealed) throw new Error("SOCIAL_SESSION_EXPIRED");
  const context = `oauth:${stateHash}`;
  const tokens = await youtube.exchangeCode({
    code: unseal(session.codeSealed, context),
    verifier: unseal(session.verifierSealed, context),
    redirectUri: session.redirectUri,
  });
  // Google lets people untick single permissions. Without all three, publishing
  // or the analytics would fail later with nothing to point at.
  const required = Object.values(youtube.youtubeScopes);
  if (!tokens.refreshToken || !required.every((scope) => tokens.scopes.includes(scope))) {
    await youtube.revokeToken(tokens.refreshToken ?? tokens.accessToken);
    throw new Error("SOCIAL_MISSING_SCOPES");
  }
  const channel = await youtube.ownChannel(tokens.accessToken);
  const sealing = tokenContext(userId, platform, channel.id);
  const now = new Date();
  return repository.upsertAccount({
    id: crypto.randomUUID(),
    userId,
    platform,
    remoteAccountId: channel.id,
    title: channel.title,
    handle: channel.handle,
    avatarUrl: channel.avatarUrl,
    scopes: tokens.scopes,
    accessTokenSealed: seal(tokens.accessToken, sealing),
    refreshTokenSealed: seal(tokens.refreshToken, sealing),
    accessTokenExpiresAt: tokens.expiresAt,
    status: "active",
    createdAt: now,
    updatedAt: now,
  });
}

/** A token that works for at least the next few minutes. */
export async function accessTokenFor(account: SocialAccountRow) {
  const context = tokenContext(account.userId, account.platform, account.remoteAccountId);
  try {
    if (account.accessTokenExpiresAt.getTime() - Date.now() > REFRESH_MARGIN_MS) return unseal(account.accessTokenSealed, context);
    if (!account.refreshTokenSealed) throw new Error("SOCIAL_RECONNECT");
    const tokens = await youtube.refreshAccessToken(unseal(account.refreshTokenSealed, context));
    await repository.updateAccount(account.id, {
      accessTokenSealed: seal(tokens.accessToken, context),
      accessTokenExpiresAt: tokens.expiresAt,
      status: "active",
      ...(tokens.refreshToken ? { refreshTokenSealed: seal(tokens.refreshToken, context) } : {}),
    });
    return tokens.accessToken;
  } catch (cause) {
    // Access was withdrawn at Google, or our key changed. Only signing in again helps.
    const lost = cause instanceof youtube.YouTubeError && cause.reason === "invalid_grant"
      || cause instanceof Error && ["SOCIAL_RECONNECT", "SOCIAL_TOKEN_UNREADABLE"].includes(cause.message);
    if (!lost) throw cause;
    await repository.updateAccount(account.id, { status: "needs_reconnect" });
    throw new Error("SOCIAL_RECONNECT");
  }
}

export async function disconnect(userId: string, id: string) {
  const account = await repository.deleteAccount(userId, id);
  if (!account) throw new Error("NOT_FOUND");
  try {
    const context = tokenContext(account.userId, account.platform, account.remoteAccountId);
    await youtube.revokeToken(unseal(account.refreshTokenSealed ?? account.accessTokenSealed, context));
  } catch { /* Unreadable tokens cannot be revoked; the row is gone either way. */ }
}
