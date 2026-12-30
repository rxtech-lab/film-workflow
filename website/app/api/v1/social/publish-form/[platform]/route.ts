import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { publishForm } from "@/lib/social/form-schema";
import { socialRouteError } from "@/lib/social/http";
import { isSocialPlatform } from "@/lib/social/platforms";

/** One platform's details form, as JSON Schema in the caller's language. */
export async function GET(request: Request, { params }: { params: Promise<{ platform: string }> }) {
  try {
    await requireApiUser(request);
    const locale = await requestLocale(request);
    const { platform } = await params;
    if (!isSocialPlatform(platform)) throw new Error("NOT_FOUND");
    return Response.json({ platform, schema: publishForm(platform, locale) }, { headers: localizedNoStoreHeaders(locale) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
