import { pageCopy } from "@/lib/i18n/web";
import { pageMetadata } from "@/lib/i18n/seo";
import { LanguagePicker } from "@/components/language-picker";
import Link from "next/link";
import { Sofia_Sans_Extra_Condensed } from "next/font/google";
import { ArrowDownToLine } from "lucide-react";
import Film from "../film";
import { Header } from "../header";
import styles from "../home.module.css";
import { getLatestRelease } from "../lib/release";
import { Mark } from "../mark";
import { MobileMenu } from "../mobile-menu";
import { Screenshots } from "../screenshots";
import { getCurrentUser, type AppUser } from "@/lib/auth";

const display = Sofia_Sans_Extra_Condensed({ variable: "--font-display", subsets: ["latin"] });

export async function generateMetadata({ params }: PageProps<"/[lang]">) {
  const { lang, tr } = pageCopy((await params).lang);
  return pageMetadata(lang, "/", tr("FlowcyCut — AI video editor for Mac"),
    tr("Edit footage, compose a score, and caption your film with an AI assistant built into your timeline. Native to macOS."));
}

export default async function Home({ params }: PageProps<"/[lang]">) {
  const copy = pageCopy((await params).lang);
  const { lang, tr, href } = copy;
  const [release, user] = await Promise.all([
    getLatestRelease(lang),
    getCurrentUser(),
  ]);

  return (
    <main className={`${styles.home} ${display.variable}`} id="overview">
      <Nav copy={copy} release={release} user={user} />
      <Film lang={lang}>
        <DownloadButton label={tr("Download for Mac")} url={release.dmgUrl} />
      </Film>

      <Screenshots tr={tr} />

      <section className={styles.end}>
        <div className={styles.endCard}>
          <h2>{tr("Start cutting.")}</h2>
          <DownloadButton label={tr("Download for Mac")} url={release.dmgUrl} />
          <div className={styles.cut} aria-hidden="true"><i /><i /><b /></div>
        </div>
      </section>

      <footer className={styles.credits}>
        <dl>
          <div><dt>{tr("Edited in")}</dt><dd>FlowcyCut for Mac</dd></div>
          <div>
            <dt>{tr("Release")}</dt>
            <dd><a href={release.url}>v{release.version}</a>, {release.date}</dd>
          </div>
          <div><dt>{tr("Runs on")}</dt><dd>{tr("Apple silicon, {size} download", { size: release.size })}</dd></div>
          <div>
            <dt>{tr("Film rendered live by")}</dt>
            <dd><a href="https://motionswift.dev">MotionSwift</a> {tr("and WebAssembly")}</dd>
          </div>
          <div><dt>{tr("Templates")}</dt><dd><Link href={href("/marketplace")}>{tr("Marketplace")}</Link></dd></div>
          <div>
            <dt>{tr("Source code")}</dt>
            <dd><a href="https://github.com/rxtech-lab/film-workflow">GitHub</a></dd>
          </div>
        </dl>
        <a href="#overview" className={styles.brand}><Mark />FlowcyCut</a>
      </footer>
    </main>
  );
}

function Nav({ release, user, copy }: {
  copy: ReturnType<typeof pageCopy>;
  release: Awaited<ReturnType<typeof getLatestRelease>>;
  user: AppUser | null;
}) {
  const { tr, href, lang } = copy;
  const links = (
    <>
      <a href="#overview">{tr("Overview")}</a>
      <a href="#features">{tr("Features")}</a>
      <Link href={href("/marketplace")}>{tr("Marketplace")}</Link>
    </>
  );
  const account = (
    <Link href={href(user ? "/dashboard" : "/login")} className={styles.account}>
      {user ? user.name : tr("Sign in")}
    </Link>
  );

  return (
    <Header>
      <nav aria-label={tr("Main navigation")}>
        <a href="#overview" className={styles.brand}><Mark />FlowcyCut</a>
        <div className={styles.links}>{links}</div>
        <div className={styles.actions}>
          {account}
          <LanguagePicker lang={lang} label={tr("Language")} />
          <a className={styles.download} href={release.dmgUrl}>
            {tr("Download")} <ArrowDownToLine size={15} aria-hidden />
          </a>
          <MobileMenu label={tr("Menu")}>{links}{account}</MobileMenu>
        </div>
      </nav>
    </Header>
  );
}

function DownloadButton({ url, label }: { url: string; label: string }) {
  return (
    <a className={styles.primary} href={url}>
      <svg width="18" height="21" viewBox="0 0 18 21" fill="currentColor" aria-hidden="true">
        <path d="M14.87 10.97c-.03-2.56 2.1-3.8 2.2-3.86a4.76 4.76 0 0 0-3.74-2.03c-1.59-.17-3.1.94-3.91.94-.82 0-2.05-.91-3.39-.88a5 5 0 0 0-4.24 2.57c-1.81 3.14-.46 7.79 1.3 10.34.86 1.24 1.89 2.64 3.23 2.59 1.29-.05 1.78-.84 3.34-.84s2 .84 3.36.81c1.4-.02 2.28-1.26 3.14-2.51a11.3 11.3 0 0 0 1.42-2.93c-.03-.01-2.68-1.03-2.71-4.2ZM12.28 3.4A4.52 4.52 0 0 0 13.36.12a4.58 4.58 0 0 0-3.04 1.56 4.3 4.3 0 0 0-1.09 3.16 3.8 3.8 0 0 0 3.05-1.44Z" />
      </svg>
      {label}
    </a>
  );
}
