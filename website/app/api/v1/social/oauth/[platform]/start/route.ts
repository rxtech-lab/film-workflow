import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { callbackURL, startSignIn } from "@/lib/social/accounts";
import { socialRouteError } from "@/lib/social/http";
import { APP_CALLBACK_SCHEME, isSocialPlatform } from "@/lib/social/platforms";

/** Opens a sign-in. The app shows `url` and waits for `callback_scheme`. */
export async function POST(request: Request, { params }: { params: Promise<{ platform: string }> }) {
  try {
    const user = await requireApiUser(request);
    const { platform } = await params;
    if (!isSocialPlatform(platform)) throw new Error("NOT_FOUND");
    const session = await startSignIn(user.id, platform, callbackURL(request, platform));
    return Response.json({ ...session, callback_scheme: APP_CALLBACK_SCHEME }, { headers: noStoreHeaders() });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
