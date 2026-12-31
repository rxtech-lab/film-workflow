"use client";

import { Globe2 } from "lucide-react";
import { contentLocale, isLanguage, languages, switchLanguage, type Language } from "@/lib/i18n/routing";
import { localeNames } from "@/lib/i18n/translations";

export function LanguagePicker({ lang, label }: { lang: Language; label: string }) {
  return (
    <label className="relative inline-flex size-9 shrink-0 items-center justify-center rounded-full hover:bg-white/10 focus-within:ring-2">
      <Globe2 size={18} aria-hidden />
      <select aria-label={label} value={lang} className="absolute inset-0 w-full cursor-pointer opacity-0"
        onChange={event => {
          const next = event.target.value;
          if (isLanguage(next)) window.location.assign(switchLanguage(next, new URL(window.location.href)));
        }}>
        {languages.map(language => (
          <option key={language} lang={language} value={language}>{localeNames[contentLocale(language)]}</option>
        ))}
      </select>
    </label>
  );
}
