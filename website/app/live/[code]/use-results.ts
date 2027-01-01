"use client";

import { useCallback, useEffect, useState } from "react";
import type { LiveResults } from "@/lib/live/schema";

/** Polls while the page is visible. A phone in a pocket shouldn't keep asking. */
export function useResults(code: string, initial: LiveResults) {
  const [results, setResults] = useState(initial);
  const refresh = useCallback(async (signal?: AbortSignal) => {
    try {
      const response = await fetch(`/api/v1/live/results/${code}`, { signal });
      if (response.ok) setResults(await response.json() as LiveResults);
    } catch { /* The last results stay until the next poll. */ }
  }, [code]);

  useEffect(() => {
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout>;
    const tick = async () => {
      if (!document.hidden) await refresh(controller.signal);
      // Spread out, so an audience that scanned together doesn't poll together.
      if (!controller.signal.aborted) timer = setTimeout(tick, 1800 + Math.random() * 400);
    };
    timer = setTimeout(tick, 500 + Math.random() * 1000);
    return () => { controller.abort(); clearTimeout(timer); };
  }, [refresh]);

  return { results, refresh };
}
