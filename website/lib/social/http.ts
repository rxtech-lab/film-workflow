import "server-only";

import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { ForbiddenError, forbiddenResponse, UnauthorizedError, unauthorizedResponse } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { t, type MessageKey } from "@/lib/i18n/messages";
import type { Locale } from "@/lib/i18n/locale";
import { failureCode } from "./publications";
import { YouTubeError } from "./youtube";

const known: Record<string, [status: number, code: string, message: MessageKey]> = {
  NOT_FOUND: [404, "not_found", "error.social.notFound"],
  INVALID_UPLOAD_SIZE: [413, "too_large", "error.social.tooLarge"],
  SOCIAL_SESSION_EXPIRED: [409, "session_expired", "error.social.sessionExpired"],
  SOCIAL_NO_CHANNEL: [409, "no_channel", "error.social.noChannel"],
  SOCIAL_MISSING_SCOPES: [409, "missing_scopes", "error.social.missingScopes"],
  SOCIAL_RECONNECT: [409, "reconnect", "error.social.reconnect"],
  SOCIAL_VIDEO_MISSING: [409, "video_missing", "error.social.videoMissing"],
  SOCIAL_BUSY: [409, "busy", "error.social.busy"],
};

export async function socialRouteError(cause: unknown) {
  if (cause instanceof UnauthorizedError) return unauthorizedResponse();
  if (cause instanceof ForbiddenError) return forbiddenResponse();
  const locale = await requestLocale();
  const headers = localizedNoStoreHeaders(locale);
  const message = cause instanceof Error ? cause.message : "SOCIAL_REQUEST_FAILED";
  const match = known[message];
  if (match) return Response.json({ code: match[1], error: t(locale, match[2]) }, { status: match[0], headers });
  if (message.startsWith("SOCIAL_NOT_CONFIGURED") || message.startsWith("STORAGE_NOT_CONFIGURED")) {
    console.error("Social publishing is not configured", { code: message });
    return Response.json({ code: "not_configured", error: t(locale, "error.social.notConfigured") }, { status: 503, headers });
  }
  console.error("Social request failed", { code: message });
  const key = cause instanceof YouTubeError ? `error.social.${failureCode(cause)}` as MessageKey : "error.social.requestFailed";
  return Response.json({ code: "social_request_failed", error: t(locale, key) }, { status: 502, headers });
}

export function badRequest(locale: Locale, details?: string) {
  return Response.json({ code: "bad_request", error: t(locale, "error.invalidRequest"), ...(details ? { details } : {}) }, { status: 400, headers: localizedNoStoreHeaders(locale) });
}

/** The request body as JSON, or null when it is not. */
export async function jsonBody(request: Request): Promise<unknown> {
  return request.json().catch(() => null);
}
