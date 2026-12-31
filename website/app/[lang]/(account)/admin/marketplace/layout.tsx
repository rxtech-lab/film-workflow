import { pageCopy } from "@/lib/i18n/web";
import { requireAdminPageUser } from "@/lib/auth";

/** The nav only hides the link; this is the gate. */
export default async function AdminMarketplaceLayout({ children, params }: { children: React.ReactNode; params: Promise<{ lang: string }> }) {
  const { lang } = pageCopy((await params).lang);
  await requireAdminPageUser(lang);
  return children;
}
