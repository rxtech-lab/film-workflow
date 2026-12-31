"use client";

import { Menu } from "lucide-react";
import { useRef, type ReactNode } from "react";
import styles from "./home.module.css";

export function MobileMenu({ children, label }: { label: string; children: ReactNode }) {
  const menu = useRef<HTMLDivElement>(null);
  return (
    <>
      <button className={styles.menu} popoverTarget="navigation" aria-label={label}>
        <Menu size={24} />
      </button>
      <div popover="auto" id="navigation" ref={menu} className={styles.popover}
        onClick={event => {
          if (event.target instanceof Element && event.target.closest("a")) menu.current?.hidePopover();
        }}>
        {children}
      </div>
    </>
  );
}
