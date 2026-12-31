import { pageCopy } from "@/lib/i18n/web";
import { AccountShell } from "@/components/account-shell";
import { requirePageUser } from "@/lib/auth";

export const metadata = { robots: { index: false, follow: false } };

export default async function AccountLayout({ children, params }: { children: React.ReactNode; params: Promise<{ lang: string }> }) {
  const { lang } = pageCopy((await params).lang);
  const user = await requirePageUser(lang);
  return <AccountShell lang={lang} user={user}>{children}</AccountShell>;
}
