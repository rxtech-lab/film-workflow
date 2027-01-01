"use client";

import { useEffect, useRef } from "react";
import type { LiveResults } from "@/lib/live/schema";
import { myRow, submitAnswers, submitRow } from "./actions";
import { useResults } from "./use-results";

/** Hosts a page written by an agent. It has no origin, no network and no way to leave its frame. */
export function DesignedPage({ code, title, source, initial }: { code: string; title: string; source: string; initial: LiveResults }) {
  const frame = useRef<HTMLIFrameElement>(null);
  const { results, refresh } = useResults(code, initial);
  const latest = useRef(results);

  useEffect(() => {
    latest.current = results;
    // An opaque origin can't be named as a target. The results are public.
    frame.current?.contentWindow?.postMessage({ type: "live:results", results }, "*");
  }, [results]);

  useEffect(() => {
    let busy = false;
    const receive = async (event: MessageEvent) => {
      const page = frame.current?.contentWindow;
      if (!page || event.source !== page || typeof event.data !== "object" || event.data === null) return;
      if (event.data.type === "live:ready") page.postMessage({ type: "live:results", results: latest.current }, "*");
      const type = event.data.type;
      if (type !== "live:submit" && type !== "live:row" && type !== "live:mine") return;
      if (busy) return page.postMessage({ type: "live:saved", id: event.data.id, error: "Still saving" }, "*");
      busy = true;
      try {
        const result = type === "live:mine" ? await myRow(code) : type === "live:row"
          ? await submitRow(code, event.data.answers) : await submitAnswers(code, event.data.answers);
        page.postMessage({ type: "live:saved", id: event.data.id, ...result }, "*");
        if (!result.error && type !== "live:mine") void refresh();
      } catch {
        page.postMessage({ type: "live:saved", id: event.data.id, error: "Connection lost" }, "*");
      } finally { busy = false; }
    };
    addEventListener("message", receive);
    return () => removeEventListener("message", receive);
  }, [code, refresh]);

  return <iframe ref={frame} title={title} srcDoc={source} sandbox="allow-scripts" referrerPolicy="no-referrer"
                 className="min-h-[calc(100dvh-4rem)] w-full flex-1 border-0 bg-white" />;
}
