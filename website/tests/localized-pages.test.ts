import { describe, expect, it, vi } from "vitest";
import { beachLine, captionWords, scenes } from "@/app/film-script";
import { notes } from "@/app/movie/movie";
import { languages, contentLocale, isLanguage, pathFor, switchLanguage } from "@/lib/i18n/routing";
import { pageMetadata } from "@/lib/i18n/seo";
import { pageCopy } from "@/lib/i18n/web";
import cn from "@/lib/i18n/web/zh-CN.json";
import hk from "@/lib/i18n/web/zh-HK.json";
import tw from "@/lib/i18n/web/zh-TW.json";
import ja from "@/lib/i18n/web/ja.json";
import { localizedField } from "@/lib/i18n/translations";
import { t } from "@/lib/i18n/messages";

vi.mock("@/app/lib/site", () => ({ getSiteUrl: () => "https://cut.flowcy.dev" }));

describe("localized pages", () => {
  it("keeps the route, filters and anchor when switching languages", () => {
    const url = new URL("https://cut.flowcy.dev/zh-HK/marketplace?kind=font&q=a%20b#results");
    expect(switchLanguage("ja", url)).toBe("/ja/marketplace?kind=font&q=a%20b#results");
    expect(switchLanguage("zh-TW", new URL("https://cut.flowcy.dev/en#features"))).toBe("/zh-TW#features");
    expect(isLanguage("jp")).toBe(false);
    expect(isLanguage("fr")).toBe(false);
    expect(pathFor("zh-CN", "/")).toBe("/zh-CN");
  });

  it("resolves existing and regional marketplace translations separately", () => {
    const translations = { "zh-Hans": { title: "电影" }, "zh-HK": { title: "電影" }, "zh-TW": { title: "影片" }, ja: { title: "映画" } };
    expect(languages.map(lang => localizedField(translations, contentLocale(lang), "title", "Film")))
      .toEqual(["Film", "电影", "電影", "影片", "映画"]);
    expect(t(contentLocale("ja"), "form.field.title")).toBe("タイトル");
  });

  it.each(languages)("generates reciprocal canonical and alternate links for %s", lang => {
    for (const path of ["/", "/marketplace", "/marketplace/123"]) {
      const canonical = "https://cut.flowcy.dev" + pathFor(lang, path);
      const metadata = pageMetadata(lang, path, "Title", "Description");
      expect(metadata.alternates?.canonical).toBe(canonical);
      expect(metadata.openGraph?.url).toBe(canonical);
      expect(metadata.alternates?.languages).toEqual(Object.fromEntries(
        [...languages, "x-default"].map(tag => [tag, `https://cut.flowcy.dev/${tag === "x-default" ? "en" : tag}${path === "/" ? "" : path}`]),
      ));
    }
  });

  it("preserves every interpolation and translates all film scenes", () => {
    const placeholders = (text: string) => (text.match(/\{\w+\}/g) ?? []).sort();
    for (const dictionary of [cn, hk, tw, ja]) {
      expect(Object.keys(dictionary).sort()).toEqual(Object.keys(cn).sort());
      for (const [key, value] of Object.entries(dictionary)) {
        expect(value.trim()).toBeTruthy();
        expect(placeholders(value), key).toEqual(placeholders(key));
      }
    }
    for (const lang of languages.filter(language => language !== "en")) {
      const { tr } = pageCopy(lang);
      for (const scene of scenes) {
        for (const key of [scene.title, scene.alt, scene.line, scene.text]) {
          if (key) expect(tr(key)).not.toBe(key);
        }
      }
    }
  });

  it.each(languages)("keeps the timed beach caption legible in %s on both layouts", lang => {
    const { tr, translateLabel } = pageCopy(lang);
    const line = tr(beachLine), caption = captionWords(line, lang);
    expect(caption.words.length).toBeGreaterThan(1);
    expect(caption.words.at(-1)).toMatch(/[^.。][.。]$/);
    for (const [width, height] of [[320, 460], [1440, 640]]) {
      const region = { x: 0, y: 0, width, height };
      const layers = notes(8.4, 0, { width, height, region, tall: height > width, scale: 1,
        font: "sans-serif", translate: translateLabel, caption });
      const words = layers.filter(layer => layer.kind === "text");
      expect(words.map(layer => layer.text).join(caption.spaced ? " " : "")).toBe(line);
      expect(new Set(words.map(layer => layer.color)).size).toBeGreaterThan(1);
      expect(layers[0].x).toBeGreaterThan(0);
      expect(layers[0].x! + layers[0].width!).toBeLessThan(width);
    }
  });
});
