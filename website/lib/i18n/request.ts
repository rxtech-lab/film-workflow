import "server-only";

import { contentLocale, isLanguage } from "./routing";
import { DEFAULT_LOCALE, negotiateLocale, type Locale } from "./locale";

/**
 * The locale of the request being handled.
 *
 * Route handlers pass their `Request`. Server actions and the helpers that
 * build error responses have none to hand, so they read the incoming headers
 * instead — which is why this lives apart from `locale.ts`: that module is
 * plain data and is bundled into client components, and `next/headers` must
 * never follow it there.
 *
 * Outside a request — a script, a unit test — the header read throws and the
 * source language stands.
 */
export async function requestLocale(request?: Request): Promise<Locale> {
  if (request) return negotiateLocale(request.headers.get("accept-language"));
  try {
    const { headers } = await import("next/headers");
    const incoming = await headers();
    const referrer = incoming.get("referer");
    // Server actions are posted from localized pages. Only use the referring
    // path for presentation, never as a redirect or authorization signal.
    if (incoming.has("next-action") && referrer) {
      const lang = URL.parse(referrer)?.pathname.split("/")[1];
      if (lang && isLanguage(lang)) return contentLocale(lang);
    }
    return negotiateLocale(incoming.get("accept-language"));
  } catch {
    return DEFAULT_LOCALE;
  }
}
