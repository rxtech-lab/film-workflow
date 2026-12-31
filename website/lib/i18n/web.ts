import { notFound } from "next/navigation";
import { contentLocale, isLanguage, pathFor, type Language } from "./routing";
import cn from "./web/zh-CN.json";
import hk from "./web/zh-HK.json";
import tw from "./web/zh-TW.json";
import ja from "./web/ja.json";

const dictionaries: Record<Exclude<Language, "en">, typeof cn> = { "zh-CN": cn, "zh-HK": hk, "zh-TW": tw, ja };

export function pageCopy(language: string) {
  if (!isLanguage(language)) notFound();
  const lang = language;
  const dictionary = lang === "en" ? undefined : dictionaries[lang];
  function tr(key: keyof typeof cn, values?: Record<string, string | number>) {
    const copy = dictionary?.[key] ?? key;
    return values ? copy.replace(/\{(\w+)\}/g, (placeholder, name) => String(values[name] ?? placeholder)) : copy;
  }
  // Canvas labels include numeric timecode and proper names that are drawn verbatim.
  function translateLabel(label: string) {
    return dictionary && Object.hasOwn(dictionary, label) ? dictionary[label as WebKey] : label;
  }
  return { translateLabel, lang, locale: contentLocale(lang), tr, href: (path: string) => pathFor(lang, path) };
}
export type WebKey = keyof typeof cn;
