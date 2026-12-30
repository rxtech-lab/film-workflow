import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { socialRouteError } from "@/lib/social/http";
import { platformConfigured, platformNames, socialPlatforms } from "@/lib/social/platforms";
import { listAccounts } from "@/lib/social/repository";
import { wireAccount } from "@/lib/social/wire";

/** The platforms on offer and the caller's connected channels. */
export async function GET(request: Request) {
  try {
    const user = await requireApiUser(request);
    const accounts = await listAccounts(user.id);
    return Response.json({
      platforms: socialPlatforms.map((id) => ({
        id,
        name: platformNames[id],
        available: platformConfigured(id),
        accounts: accounts.filter((account) => account.platform === id).map(wireAccount),
      })),
    }, { headers: localizedNoStoreHeaders(await requestLocale(request)) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
