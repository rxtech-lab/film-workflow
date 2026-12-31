import type { Metadata } from "next";
import { Geist, Geist_Mono } from "next/font/google";
import { getSiteUrl } from "./lib/site";
import "./globals.css";

const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

const title = "FlowcyCut — AI video editor for Mac";
const description =
  "Edit footage, compose a score, and caption your film with an AI assistant built into your timeline. Native to macOS.";

export const metadata: Metadata = {
  metadataBase: new URL(getSiteUrl()),
  title,
  description,
  alternates: { canonical: "/" },
  applicationName: "FlowcyCut",
  keywords: [
    "FlowcyCut",
    "film workflow",
    "macOS",
    "AI music generation",
    "narration",
    "captions",
    "Remotion",
  ],
  openGraph: {
    title,
    description,
    type: "website",
    siteName: "FlowcyCut",
    url: "/",
  },
  twitter: {
    card: "summary_large_image",
    title,
    description,
  },
};

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html
      lang="en"
      className={`${geistSans.variable} ${geistMono.variable} h-full antialiased`}
    >
      <body className="min-h-full flex flex-col">{children}</body>
    </html>
  );
}
