import { proxy as authProxy } from "@/lib/auth";
import type { NextFetchEvent, NextRequest } from "next/server";

export default function proxy(request: NextRequest, event: NextFetchEvent) {
  return authProxy(request, event);
}

/**
 * The proxy only refreshes the browser's session cookie — it never blocks a
 * request. The matcher covers the browser's account and sign-in pages.
 * Audience pages under /live have no account.
 * The macOS API routes authenticate bearer tokens directly.
 */
export const config = {
  matcher: [
    "/((?!live/|api/auth|api/v1|api/oauth|api/jobs|\\.well-known|_next/static|_next/image|favicon.ico|sitemap.xml|robots.txt|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)",
  ],
};
