import type { Metadata } from "next";
import { getSiteUrl } from "@/app/lib/site";
import { languages, pathFor, type Language } from "./routing";

const ogLocales = { en: "en_US", "zh-CN": "zh_CN", "zh-HK": "zh_HK", "zh-TW": "zh_TW", ja: "ja_JP" };

export function alternates(path: string) {
  const url = (lang: Language) => getSiteUrl() + pathFor(lang, path);
  return { ...Object.fromEntries(languages.map(lang => [lang, url(lang)])), "x-default": url("en") };
}

export function pageMetadata(lang: Language, path: string, title: string, description: string, preview?: string | null): Metadata {
  const canonical = getSiteUrl() + pathFor(lang, path);
  // The English social card has baked-in copy. Use the original still elsewhere.
  const artwork = lang === "en" ? "/opengraph-image" : "/videos/coast-share.jpg";
  const images = [{ url: preview || getSiteUrl() + artwork, alt: title }];
  return {
    title, description,
    alternates: { canonical, languages: alternates(path) },
    openGraph: {
      title, description, url: canonical, siteName: "FlowcyCut", type: "website", images,
      locale: ogLocales[lang],
      alternateLocale: languages.filter(other => other !== lang).map(other => ogLocales[other]),
    },
    twitter: { card: "summary_large_image", title, description, images },
  };
}
