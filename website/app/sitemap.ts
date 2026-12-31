import type { MetadataRoute } from "next";
import { eq } from "drizzle-orm";
import { db } from "@/lib/db";
import { marketplaceItems } from "@/lib/db/schema";
import { languages, pathFor } from "@/lib/i18n/routing";
import { alternates } from "@/lib/i18n/seo";
import { getSiteUrl } from "./lib/site";

export const dynamic = "force-dynamic";

export default async function sitemap(): Promise<MetadataRoute.Sitemap> {
  const items = process.env.DATABASE_URL
    ? await db.select({ id: marketplaceItems.id }).from(marketplaceItems).where(eq(marketplaceItems.status, "published"))
    : [];
  const paths = ["/", "/marketplace", ...items.map(item => `/marketplace/${item.id}`)];
  return paths.flatMap(path => languages.map(lang => ({
    url: getSiteUrl() + pathFor(lang, path),
    alternates: { languages: alternates(path) },
  })));
}
