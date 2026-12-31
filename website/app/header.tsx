"use client";

import { useSyncExternalStore, type ReactNode } from "react";
import styles from "./home.module.css";

function subscribeToScroll(notify: () => void) {
  window.addEventListener("scroll", notify, { passive: true });
  return () => window.removeEventListener("scroll", notify);
}

/** Spans the page at the top, and shrinks to a floating bar once the page scrolls. */
export function Header({ children }: { children: ReactNode }) {
  const compact = useSyncExternalStore(subscribeToScroll, () => window.scrollY > 40, () => false);
  return <header className={styles.header} data-compact={compact || undefined}>{children}</header>;
}
