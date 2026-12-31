import { pageCopy } from "@/lib/i18n/web";
import { LanguagePicker } from "@/components/language-picker";
import type { Language } from "@/lib/i18n/routing";
import Link from "next/link";
import { LogOut } from "lucide-react";
import { AccountNavigation } from "@/components/account-navigation";
import { isAdmin, signOut, type AppUser } from "@/lib/auth";

export function AccountShell({ lang, user, children }: { lang: Language; user: AppUser; children: React.ReactNode }) {
  const { href, tr } = pageCopy(lang);
  const home = href("/");
  async function logout() {
    "use server";
    await signOut({ redirectTo: home });
  }
  return (
    <main className="min-h-screen bg-ink text-fg md:grid md:grid-cols-[250px_1fr]">
      <aside className="border-b border-line bg-surface p-6 md:sticky md:top-0 md:h-screen md:border-r md:border-b-0">
        <Link href={home} className="font-mono text-xs tracking-[.22em] uppercase">FlowcyCut</Link>
        <LanguagePicker lang={lang} label={tr("Language")} />
        <AccountNavigation isAdmin={isAdmin(user)} />
        <div className="mt-8 border-t border-line pt-5"><p className="truncate text-sm">{user.email || user.name}</p><form action={logout}><button className="mt-3 inline-flex items-center gap-2 text-sm text-muted hover:text-fg" type="submit"><LogOut size={14} /> {tr("Sign out")}</button></form></div>
      </aside>
      <div className="min-w-0 p-6 md:p-10">{children}</div>
    </main>
  );
}
