"use client";

import { useState, useTransition } from "react";
import type { LiveField, LiveResults } from "@/lib/live/schema";
import { submitAnswers } from "./actions";
import { useResults } from "./use-results";

export type Copy = Record<"submit" | "saving" | "saved" | "closed" | "results" | "people" | "message" | "average" | "failed", string>;

export function VoteForm({ code, fields, initial, answers, copy, locale }: {
  code: string; fields: LiveField[]; initial: LiveResults; answers: Record<string, string>; copy: Copy; locale: string;
}) {
  const { results, refresh } = useResults(code, initial);
  const [draft, setDraft] = useState(answers);
  const [saved, setSaved] = useState(Object.keys(answers).length > 0);
  const [error, setError] = useState<string>();
  const [pending, start] = useTransition();
  const filled = Object.fromEntries(Object.entries(draft).filter(([, value]) => value.trim()));
  const number = new Intl.NumberFormat(locale);
  const percent = new Intl.NumberFormat(locale, { style: "percent" });

  const choose = (id: string, value: string) => { setDraft(old => ({ ...old, [id]: value })); setSaved(false); setError(undefined); };
  const submit = () => start(async () => {
    try {
      const result = await submitAnswers(code, filled);
      setError(result.error);
      setSaved(!result.error);
      if (!result.error) await refresh();
    } catch { setError(copy.failed); }
  });

  return (
    <main className="mx-auto w-full max-w-md flex-1 px-5 pb-6 pt-10">
      <h1 className="text-sm font-medium text-muted">{results.title}</h1>
      <form onSubmit={event => { event.preventDefault(); submit(); }}>
        {fields.map(field => {
          const tally = results.fields.find(item => item.id === field.id);
          const shows = saved || !results.open;
          return (
            <fieldset key={field.id} disabled={!results.open || pending} className="mt-4">
              <legend className="text-2xl font-semibold leading-snug text-balance">{field.label}</legend>
              <div className="mt-5 grid gap-3">
                {field.kind === "choice" && field.options.map(option => {
                  const count = tally?.options.find(item => item.id === option.id);
                  const picked = draft[field.id] === option.id;
                  return (
                    <label key={option.id} className={`relative flex min-h-14 cursor-pointer items-center gap-3 overflow-hidden rounded-2xl border px-4 transition-colors has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-accent ${picked ? "border-accent bg-elevated" : "border-line bg-surface"}`}>
                      {shows && <span aria-hidden className="absolute inset-y-0 left-0 bg-accent/20 transition-[width] duration-700" style={{ width: `${(count?.share ?? 0) * 100}%` }} />}
                      <input type="radio" name={field.id} value={option.id} checked={picked} onChange={() => choose(field.id, option.id)} className="relative size-5 accent-accent" />
                      <span className="relative flex-1 py-3 text-lg">{option.label}</span>
                      {shows && <span className="relative tabular-nums text-muted">{percent.format(count?.share ?? 0)}</span>}
                    </label>
                  );
                })}
                {field.kind === "rating" && (
                  <div className="grid grid-cols-5 gap-2">
                    {["1", "2", "3", "4", "5"].map(value => (
                      <label key={value} className={`grid min-h-14 cursor-pointer place-items-center rounded-2xl border text-xl font-semibold has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-accent ${draft[field.id] === value ? "border-accent bg-accent text-black" : "border-line bg-surface"}`}>
                        <input type="radio" name={field.id} value={value} checked={draft[field.id] === value} onChange={() => choose(field.id, value)} className="sr-only" />
                        {value}
                      </label>
                    ))}
                  </div>
                )}
                {field.kind === "rating" && shows && tally && <p className="tabular-nums text-muted">{copy.average.replace("{value}", tally.average.toFixed(1))}</p>}
                {field.kind === "text" && (
                  <textarea aria-label={field.label} placeholder={copy.message} maxLength={280} rows={3} value={draft[field.id] ?? ""} onChange={event => choose(field.id, event.target.value)}
                            className="w-full rounded-2xl border border-line bg-surface p-4 text-lg placeholder:text-muted" />
                )}
              </div>
            </fieldset>
          );
        })}
        {results.open && (
          <button type="submit" disabled={pending || saved || Object.keys(filled).length === 0}
                  className="mt-6 min-h-14 w-full rounded-2xl bg-accent text-lg font-semibold text-black transition-opacity disabled:opacity-40">
            {pending ? copy.saving : copy.submit}
          </button>
        )}
      </form>
      <p role="status" className={`mt-4 min-h-6 text-center ${error ? "text-red-400" : "text-muted"}`}>
        {error ?? (!results.open ? copy.closed : saved ? copy.saved : "")}
      </p>
      <p className="mt-2 text-center text-sm tabular-nums text-muted">
        {copy.results} · {copy.people.replace("{count}", number.format(results.total))}
      </p>
    </main>
  );
}
