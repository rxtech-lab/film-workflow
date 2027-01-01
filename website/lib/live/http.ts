import "server-only";

import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { UnauthorizedError, unauthorizedResponse } from "@/lib/auth/bearer";
import { t, type MessageKey } from "@/lib/i18n/messages";
import { requestLocale } from "@/lib/i18n/request";

const known: Record<string, [status: number, code: string, message: MessageKey]> = {
  LIVE_NOT_FOUND: [404, "not_found", "error.live.notFound"],
  LIVE_CLOSED: [409, "closed", "error.live.closed"],
  LIVE_TOO_MANY: [409, "too_many", "error.live.tooMany"],
  LIVE_FULL: [409, "full", "error.live.full"],
  LIVE_INVALID: [400, "bad_request", "error.invalidRequest"],
};

/** The text for a failure, without its details. */
export function liveFailure(cause: unknown): [status: number, code: string, message: MessageKey] {
  const message = cause instanceof Error ? cause.message : "";
  if (known[message]) return known[message];
  console.error("Audience app request failed", { code: message.split("\n")[0].slice(0, 120) });
  return [502, "live_request_failed", "error.live.requestFailed"];
}

export async function liveRouteError(cause: unknown, request: Request) {
  if (cause instanceof UnauthorizedError) return unauthorizedResponse();
  const locale = await requestLocale(request);
  const [status, code, message] = liveFailure(cause);
  return Response.json({ code, error: t(locale, message) }, { status, headers: localizedNoStoreHeaders(locale) });
}
