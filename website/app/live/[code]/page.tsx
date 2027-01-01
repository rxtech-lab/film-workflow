import type { Metadata } from "next";
import { cookies } from "next/headers";
import { notFound } from "next/navigation";
import { cache } from "react";
import { t, type MessageKey } from "@/lib/i18n/messages";
import { requestLocale } from "@/lib/i18n/request";
import { appResults, findApp } from "@/lib/live/apps";
import { frameDocument } from "@/lib/live/frame";
import { voterAnswers } from "@/lib/live/repository";
import { DesignedPage } from "./designed-page";
import { voterCookie, voterPattern } from "./voter";
import { VoteForm, type Copy } from "./vote-form";

const load = cache(findApp);

type Props = { params: Promise<{ code: string }> };

export async function generateMetadata({ params }: Props): Promise<Metadata> {
  const app = await load((await params).code);
  return { title: app ? `${app.title} · FlowcyCut` : "FlowcyCut" };
}

const keys = ["submit", "saving", "saved", "closed", "results", "people", "message", "average"] as const;

export default async function LivePage({ params }: Props) {
  const { code } = await params;
  const app = await load(code);
  if (!app) notFound();
  const locale = await requestLocale();
  const voter = (await cookies()).get(voterCookie)?.value;
  const [results, answers] = await Promise.all([
    appResults(app), !app.page && voter && voterPattern.test(voter) ? voterAnswers(app.id, voter) : {},
  ]);
  const copy = {
    ...Object.fromEntries(keys.map(key => [key, t(locale, `live.${key}` as MessageKey)])), failed: t(locale, "error.live.requestFailed"),
  } as Copy;
  return (
    <>
      {app.page
        ? <DesignedPage key={code} code={code} title={app.title} source={frameDocument(app.page, app.fields, app.table)} initial={results} />
        : <VoteForm code={code} fields={app.fields} initial={results} answers={answers} copy={copy} locale={locale} />}
      <footer className="px-5 py-4 text-center text-xs text-muted">{t(locale, "live.footer")}</footer>
    </>
  );
}
