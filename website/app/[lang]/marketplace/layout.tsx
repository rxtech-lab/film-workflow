import { pageCopy } from "@/lib/i18n/web";
import { pageMetadata } from "@/lib/i18n/seo";
import { LanguagePicker } from "@/components/language-picker";
import type { Metadata } from "next";
import Link from "next/link";
import { getCurrentUser } from "@/lib/auth";
import { getLatestRelease } from "../../lib/release";
import { Mark } from "../../mark";

export async function generateMetadata({ params }: LayoutProps<"/[lang]/marketplace">): Promise<Metadata> {
  const { lang, tr } = pageCopy((await params).lang);
  return pageMetadata(lang, "/marketplace", `${tr("Marketplace")} — FlowcyCut`,
    tr("Footage, music, sound effects, fonts, transitions and Remotion compositions you can drop straight into FlowcyCut."));
}

/**
 * The public storefront. Anyone can browse; buying and installing happen in
 * the app, so the header's call to action is the download.
 */
export default async function MarketplaceLayout({ children, params }: LayoutProps<"/[lang]/marketplace">) {
  const { lang, tr, href } = pageCopy((await params).lang);
  const [release, user] = await Promise.all([getLatestRelease(lang), getCurrentUser()]);
  return (
    <div className="flex min-h-screen flex-col">
      <header className="sticky top-0 z-50 border-b border-line bg-ink/85 backdrop-blur">
        <nav className="mx-auto flex max-w-6xl items-center flex-wrap justify-between gap-2 px-4 py-4 sm:px-6">
          <div className="flex items-center gap-5">
            <Link href={href("/")} className="flex items-center gap-3">
              <Mark />
              <span className="font-mono text-[11px] tracking-[0.26em] uppercase">
                FlowcyCut
              </span>
            </Link>
            <Link href={href("/marketplace")} className="hidden sm:inline font-mono text-[11px] tracking-[0.14em] text-accent uppercase">
              {tr("Marketplace")}
            </Link>
          </div>
          <div className="flex items-center gap-2 sm:gap-5">
            <LanguagePicker lang={lang} label={tr("Language")} />
            <Link
              href={href(user ? "/dashboard" : "/login")}
              className="max-w-[5rem] sm:max-w-[9rem] truncate font-mono text-[11px] tracking-[0.14em] text-muted transition-colors hover:text-accent"
            >
              {user ? user.name : tr("Sign in")}
            </Link>
            <a href={release.dmgUrl} className="rounded-full bg-fg px-2 sm:px-4 py-1.5 text-xs sm:text-sm font-medium text-ink transition-opacity hover:opacity-80">
              {tr("Download")}
            </a>
          </div>
        </nav>
      </header>
      <main className="mx-auto w-full max-w-6xl flex-1 px-6 py-12">{children}</main>
      <footer className="border-t border-line px-6 py-10">
        <div className="mx-auto flex max-w-6xl flex-col items-center justify-between gap-5 font-mono text-[11px] tracking-[0.14em] text-muted uppercase sm:flex-row">
          <div className="flex items-center gap-3">
            <Mark />
            <span>FlowcyCut</span>
          </div>
          <p>{tr("Buy and install from inside the app · macOS · Apple Silicon")}</p>
        </div>
      </footer>
    </div>
  );
}
