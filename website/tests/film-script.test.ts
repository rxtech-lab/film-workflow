import { describe, expect, it } from "vitest";
import { facingAt, hasParted } from "../app/film-script";

describe("closing picture", () => {
  const viewport = 1000, height = 3100;

  const pinned = height - viewport;

  it("waits until the picture fills the window, then turns the lamp with the scroll", () => {
    expect(facingAt(viewport, height, viewport)).toBe(0);
    expect(facingAt(0, height, viewport)).toBe(0);
    const turned = [0, 0.1, 0.2, 0.3, 0.4, 0.5].map(part => facingAt(-part * pinned, height, viewport));
    expect(turned).toEqual([...turned].sort((a, b) => a - b));
    expect(new Set(turned).size).toBe(turned.length);
  });

  it("reaches the viewer as the halves part, not before", () => {
    // The blade has crossed at 30%, and the halves let go at 45%.
    expect(facingAt(-0.3 * pinned, height, viewport)).toBeLessThan(0.6);
    expect(facingAt(-0.5 * pinned, height, viewport)).toBe(1);
    expect(hasParted(-0.5 * pinned, height, viewport)).toBe(false);
    expect(facingAt(-pinned, height, viewport)).toBe(1);
    expect(hasParted(-pinned, height, viewport)).toBe(true);
  });
});
