"use client";

import { useParams } from "next/navigation";
import { useMemo } from "react";
import { pageCopy } from "./web";

export function usePageCopy() {
  const { lang } = useParams<{ lang: string }>();
  return useMemo(() => pageCopy(lang), [lang]);
}
