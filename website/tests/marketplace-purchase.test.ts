import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

type Item = { id: string; status: string; pricePoints: number; title: string; kind: string };

function setup(item: Item, options: { existing?: boolean } = {}) {
  const purchases: Array<Record<string, unknown>> = [];
  vi.doMock("@/lib/marketplace/repository", () => ({
    requireItem: async () => item,
    findPurchase: async () => (options.existing ? { id: "p-existing", itemId: item.id, pointsCharged: item.pricePoints } : undefined),
    insertPurchase: async (row: Record<string, unknown>) => { purchases.push(row); return { id: "p-new", ...row }; },
  }));
  return { purchases };
}

const user = { id: "user-a", name: "A", email: "a@example.com", roles: ["user"] };
const paid: Item = { id: "item-1", status: "published", pricePoints: 120, title: "Bars Swipe", kind: "transition" };

describe("purchaseItem", () => {
  beforeEach(() => vi.resetModules());
  afterEach(() => vi.doUnmock("@/lib/marketplace/repository"));

  it("records a free claim with a stable idempotency key", async () => {
    const { purchases } = setup({ ...paid, pricePoints: 0 });
    const { purchaseItem } = await import("@/lib/marketplace/purchase");
    const result = await purchaseItem(user, paid.id);
    expect(result.alreadyOwned).toBe(false);
    expect(purchases[0]).toEqual({ userId: "user-a", itemId: "item-1", idempotencyKey: "marketplace:user-a:item-1" });
  });

  it("rejects new purchases of previously priced items", async () => {
    const { purchases } = setup(paid);
    const { purchaseItem } = await import("@/lib/marketplace/purchase");
    await expect(purchaseItem(user, paid.id)).rejects.toThrow("PURCHASE_UNAVAILABLE");
    expect(purchases).toHaveLength(0);
  });

  it("returns the existing paid entitlement", async () => {
    const { purchases } = setup(paid, { existing: true });
    const { purchaseItem } = await import("@/lib/marketplace/purchase");
    const result = await purchaseItem(user, paid.id);
    expect(result.alreadyOwned).toBe(true);
    expect(result.purchase).toMatchObject({ id: "p-existing", pointsCharged: 120 });
    expect(purchases).toHaveLength(0);
  });

  it("does not sell drafts", async () => {
    setup({ ...paid, status: "draft" });
    const { purchaseItem } = await import("@/lib/marketplace/purchase");
    await expect(purchaseItem(user, paid.id)).rejects.toThrow("NOT_FOUND");
  });
});
