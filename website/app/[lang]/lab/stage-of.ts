import { beachLine, captionWords } from "../../film-script";
import type { Stage } from "../../movie/stage";
/** The stage the page would use at this window size. */
export function stageOf(width: number, height: number, scale = 1): Stage {
  const tall = width < height, region = tall ? { x: 0, y: 72, width: 390, height: 538 } : { x: 0, y: 72, width: 1440, height: 603 };
  return { width: width * scale, height: height * scale, scale, tall, region: { x: region.x * scale, y: region.y * scale, width: region.width * scale, height: region.height * scale }, font: "sans-serif", translate: key => key, caption: captionWords(beachLine, "en") };
}
