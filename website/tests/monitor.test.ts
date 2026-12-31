import { describe, expect, it } from "vitest";
import { frameAt } from "@/app/movie/cues";
import { monitorFrame, monitorSettings, roomExposure } from "@/app/movie/world/monitor";

describe("Northbound monitor feeds", () => {
  it("keeps the whole program image and scales its linear exposure", () => {
    const { crop, power } = monitorSettings("beacon", 960, 540, 0.85);
    expect(crop).toEqual([0, 0, 1, 1]);
    expect(power * roomExposure).toBeCloseTo(1.85 * 0.85);
  });

  it("crops toward the subject and centers a wide display vertically", () => {
    expect(monitorSettings("coast", 8, 9).crop).toEqual([0.37, 0, 0.5, 1]);
    expect(monitorSettings("shore", 32, 9).crop).toEqual([0, 0.25, 1, 0.5]);
  });

  it("loops the drive by time and seeks the other cameras by edit position", () => {
    expect(monitorFrame("road", 0, 20)).toBeCloseTo(0.4);
    expect(monitorFrame("beacon", 18, 20)).toBe(frameAt("beacon", 18));
  });
});
