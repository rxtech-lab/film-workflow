import { UnauthorizedError, unauthorizedResponse } from "@/lib/auth/bearer";
import { localeHeaders, type Locale } from "@/lib/i18n/locale";
import { requestLocale } from "@/lib/i18n/request";
import { t } from "@/lib/i18n/messages";

export function noStoreHeaders(extra?: HeadersInit) {
  return { "Cache-Control": "private, no-store", ...Object.fromEntries(new Headers(extra)) };
}

/** `noStoreHeaders` for a body whose text was chosen by `Accept-Language`. */
export function localizedNoStoreHeaders(locale: Locale, extra?: HeadersInit) {
  return noStoreHeaders(localeHeaders(locale, extra));
}

export async function aiRouteError(cause: unknown) {
  if (cause instanceof UnauthorizedError) return unauthorizedResponse();
  const locale = await requestLocale();
  const headers = localizedNoStoreHeaders(locale);
  const code = cause instanceof Error ? cause.message : "AI_REQUEST_FAILED";
  console.error("AI request failed", { code });
  return Response.json({ code: "ai_request_failed", error: t(locale, "error.ai.requestFailed") }, { status: 502, headers });
}
