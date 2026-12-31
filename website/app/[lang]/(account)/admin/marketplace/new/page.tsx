import { pageCopy } from "@/lib/i18n/web";
import Link from "next/link";
import { MarketplaceItemForm } from "@/components/marketplace-item-form";
import { listAllCategories } from "@/lib/marketplace/repository";

export default async function NewMarketplaceItemPage({ params }: { params: Promise<{ lang: string }> }) {
  const { tr, href } = pageCopy((await params).lang);
  const categories = await listAllCategories();
  return (
    <div className="mx-auto max-w-3xl">
      <Link href={href("/admin/marketplace")} className="text-sm text-muted hover:text-fg">← {tr("Marketplace")}</Link>
      <p className="mt-6 font-mono text-xs tracking-[.2em] text-accent uppercase">{tr("Admin")}</p>
      <h1 className="mt-2 text-4xl font-semibold">{tr("New item")}</h1>
      <p className="mt-3 text-muted">{tr("Pick a kind and the form shows what that kind needs. Files upload as soon as the draft is created.")}</p>
      <MarketplaceItemForm item={null} descriptorText="" categories={categories} />
    </div>
  );
}
