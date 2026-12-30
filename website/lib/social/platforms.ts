import { socialPlatformEnum } from "@/lib/db/schema";

/**
 * The platforms a film can be published to. Adding one means a value in
 * `social_platform`, an entry here, a form in `form-schema.ts` and a client
 * like `youtube.ts`; the app draws whatever this lists.
 */
export const socialPlatforms = socialPlatformEnum.enumValues;
export type SocialPlatform = (typeof socialPlatforms)[number];

export const platformNames: Record<SocialPlatform, string> = { youtube: "YouTube" };

export function isSocialPlatform(value: string): value is SocialPlatform {
  return (socialPlatforms as readonly string[]).includes(value);
}

/** Where the app's sign-in sheet is waiting to be sent back to. */
export const APP_CALLBACK_SCHEME = "filmstudio-social";

export function platformConfigured(platform: SocialPlatform) {
  switch (platform) {
    case "youtube":
      return Boolean(process.env.YOUTUBE_OAUTH_CLIENT_ID?.trim() && process.env.YOUTUBE_OAUTH_CLIENT_SECRET?.trim());
  }
}
