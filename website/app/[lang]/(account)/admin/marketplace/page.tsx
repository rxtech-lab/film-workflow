import { pageCopy } from "@/lib/i18n/web";
import Link from "next/link";
import { ArrowLeft, ArrowRight, Plus, Tags } from "lucide-react";
import { togglePublishAction } from "@/lib/marketplace/actions";
import { DeleteMarketplaceItem } from "@/components/marketplace-delete-item";
import { listAllItemsForAdmin } from "@/lib/marketplace/repository";
import { t } from "@/lib/i18n/messages";
import { resolutionLabel } from "@/lib/marketplace/schema";
import { availabilityLabel } from "@/lib/marketplace/storefront";

function pageHref(page: number) {
  return `/admin/marketplace?page=${Math.max(1, page)}`;
}

export default async function AdminMarketplacePage({ params, searchParams }: { params: Promise<{ lang: string }>; searchParams: Promise<{ page?: string }> }) {
  const { lang, locale, tr, href } = pageCopy((await params).lang);
  const query = await searchParams;
  const requested = Number.parseInt(query.page ?? "1", 10);
  const { items, total, currentPage, pageCount } = await listAllItemsForAdmin(Number.isSafeInteger(requested) && requested > 0 ? requested : 1);
  return (
    <div className="mx-auto max-w-5xl">
      <div className="flex flex-wrap items-end justify-between gap-4">
        <div>
          <p className="font-mono text-xs tracking-[.2em] text-accent uppercase">{tr("Admin")}</p>
          <h1 className="mt-2 text-4xl font-semibold">{tr("Marketplace")}</h1>
          <p className="mt-3 max-w-2xl text-muted">{tr("Footage, Remotion compositions, sounds, fonts and effects the app can install. Drafts stay invisible until published.")}</p>
        </div>
        <div className="flex items-center gap-3">
          <Link href={href("/admin/marketplace/taxonomy")} className="inline-flex items-center gap-2 rounded-full border border-line px-4 py-2 text-sm hover:bg-elevated"><Tags size={14} /> {tr("Sidebar")}</Link>
          <Link href={href("/admin/marketplace/new")} className="inline-flex items-center gap-2 rounded-full bg-accent px-4 py-2 text-sm font-medium text-black"><Plus size={14} /> {tr("New item")}</Link>
        </div>
      </div>
      <div className="mt-8 overflow-hidden rounded-2xl border border-line bg-surface">
        <table className="w-full text-left text-sm">
          <thead className="bg-elevated text-muted"><tr><th className="p-4">{tr("Item")}</th><th className="p-4">{tr("Kind")}</th><th className="p-4">{tr("Category")}</th><th className="p-4">{tr("Availability")}</th><th className="p-4">{tr("Status")}</th><th className="p-4"><span className="sr-only">{tr("Actions")}</span></th></tr></thead>
          <tbody className="divide-y divide-line">
            {items.length === 0 ? <tr><td className="p-4 text-muted" colSpan={6}>{tr("No items yet.")}</td></tr> : null}
            {items.map((item) => (
              <tr key={item.id}>
                <td className="p-4"><Link href={href(`/admin/marketplace/${item.id}`)} className="block font-medium hover:text-accent">{item.title}</Link><small className="text-xs text-muted">{item.contentFilename ?? tr("No content file")}{item.kind === "footage" && resolutionLabel(item.metadata) ? ` · ${resolutionLabel(item.metadata)}` : ""} · {tr("updated")} {item.updatedAt.toLocaleDateString(lang)}</small></td>
                <td className="p-4">{t(locale, `kind.${item.kind}.label`)}</td>
                <td className="p-4">{item.categoryName}</td>
                <td className="p-4">{tr(availabilityLabel(item.pricePoints))}</td>
                <td className="p-4"><span className={`rounded-full px-2 py-0.5 text-xs ${item.status === "published" ? "bg-accent/10 text-accent" : "bg-elevated text-muted"}`}>{tr(item.status)}</span></td>
                <td className="p-4">
                  <div className="flex justify-end gap-2">
                    <form action={togglePublishAction}><input type="hidden" name="id" value={item.id} /><input type="hidden" name="published" value={item.status === "published" ? "false" : "true"} /><button type="submit" className="rounded-full border border-line px-3 py-1 text-xs hover:bg-elevated" disabled={item.status !== "published" && !item.contentKey} title={item.status !== "published" && !item.contentKey ? tr("Upload the content file first") : undefined}>{item.status === "published" ? tr("Unpublish") : tr("Publish")}</button></form>
                    <DeleteMarketplaceItem id={item.id} title={item.title} className="rounded-full border border-line px-3 py-1 text-xs text-red-400 hover:bg-elevated disabled:opacity-40" />
                  </div>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {pageCount > 1 ? (
        <nav className="mt-6 flex items-center justify-between text-sm" aria-label={tr("Item pages")}>
          {currentPage > 1 ? <Link href={href(pageHref(currentPage - 1))} className="inline-flex items-center gap-2"><ArrowLeft size={14} /> {tr("Previous")}</Link> : <span className="inline-flex items-center gap-2 text-muted opacity-40"><ArrowLeft size={14} /> {tr("Previous")}</span>}
          <span>{tr("Page {page} of {pages} · {total} items", { page: currentPage, pages: pageCount, total: total.toLocaleString(lang) })}</span>
          {currentPage < pageCount ? <Link href={href(pageHref(currentPage + 1))} className="inline-flex items-center gap-2">{tr("Next")} <ArrowRight size={14} /></Link> : <span className="inline-flex items-center gap-2 text-muted opacity-40">{tr("Next")} <ArrowRight size={14} /></span>}
        </nav>
      ) : null}
    </div>
  );
}
