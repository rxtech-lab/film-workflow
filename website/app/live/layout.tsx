import type { Metadata, Viewport } from "next";
import { Geist } from "next/font/google";
import { requestLocale } from "@/lib/i18n/request";
import { getSiteUrl } from "../lib/site";
import "../globals.css";

const geistSans = Geist({ variable: "--font-geist-sans", subsets: ["latin"] });

export const metadata: Metadata = {
  metadataBase: new URL(getSiteUrl()),
  applicationName: "FlowcyCut",
  robots: { index: false, follow: false },
};

export const viewport: Viewport = { themeColor: "#08090a" };

/** Outside `[lang]`: the link is read aloud and scanned, so it carries no language. */
export default async function LiveLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang={await requestLocale()} className={`${geistSans.variable} h-full antialiased`}>
      <body className="flex min-h-full flex-col">{children}</body>
    </html>
  );
}
