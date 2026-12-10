import { legacyFilmMedia } from "@/lib/ai/legacy-film-media";

export const maxDuration = 300;

export function POST(request: Request) {
  return legacyFilmMedia(request, "/api/v1/ai/images");
}
