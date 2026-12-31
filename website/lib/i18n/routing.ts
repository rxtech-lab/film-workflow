import type { Locale } from "./locale";

// Keep existing zh-Hans marketplace rows and API clients compatible with the public zh-CN URL.
export const languages = ["en", "zh-CN", "zh-HK", "zh-TW", "ja"] as const;
export type Language = typeof languages[number];

export function isLanguage(value: string): value is Language {
  return languages.some(lang => lang === value);
}

export function contentLocale(lang: Language): Locale {
  return lang === "zh-CN" ? "zh-Hans" : lang;
}

export function pathFor(lang: Language, path = "") {
  return `/${lang}${path === "/" ? "" : path}`;
}

export function switchLanguage(lang: Language, url: URL) {
  return pathFor(lang, url.pathname.replace(/^\/[^/]+/, "")) + url.search + url.hash;
}
