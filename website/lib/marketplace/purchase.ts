import "server-only";

import type { AppUser } from "@/lib/auth";
import { findPurchase, insertPurchase, requireItem } from "@/lib/marketplace/repository";

/** Claim a free item or return the user's existing entitlement. */
export async function purchaseItem(user: AppUser, itemId: string) {
  const item = await requireItem(itemId);
  if (item.status !== "published") throw new Error("NOT_FOUND");

  const existing = await findPurchase(user.id, item.id);
  if (existing) return { item, purchase: existing, alreadyOwned: true };

  if (item.pricePoints > 0) throw new Error("PURCHASE_UNAVAILABLE");

  const purchase = await insertPurchase({
    userId: user.id,
    itemId: item.id,
    idempotencyKey: `marketplace:${user.id}:${item.id}`,
  });
  return { item, purchase, alreadyOwned: false };
}
