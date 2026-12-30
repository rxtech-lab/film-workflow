import { acceptCallback } from "@/lib/social/accounts";
import { isSocialPlatform } from "@/lib/social/platforms";

/**
 * Where the platform sends the browser after consent. It has no session of its
 * own to check, so all it does is park the code and wake the app; the app then
 * finishes with its own sign-in at `/api/v1/social/oauth/{platform}/finish`.
 */
export async function GET(request: Request, { params }: { params: Promise<{ platform: string }> }) {
  const { platform } = await params;
  if (!isSocialPlatform(platform)) return new Response("Not found", { status: 404 });
  const location = await acceptCallback(platform, new URL(request.url).searchParams).catch((cause: unknown) => {
    console.error("OAuth callback failed", { platform, reason: cause instanceof Error ? cause.message : "unknown" });
    return `filmstudio-social://oauth/${platform}?error=failed`;
  });
  return new Response(null, { status: 302, headers: { Location: location, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" } });
}
