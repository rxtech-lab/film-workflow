import type { Place } from "../../movie/world/engine";
export async function placeOf(shot: string): Promise<Place> {
  if (shot === "shore") return (await import("../../movie/world/shore")).shore();
  if (shot === "road") return (await import("../../movie/world/road")).road();
  if (shot === "rain") return (await import("../../movie/world/rain")).rain();
  if (shot === "set") return (await import("../../movie/world/set")).set();
  return (await import("../../movie/world/coast")).coast(shot === "beacon");
}
