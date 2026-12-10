import "server-only";
import { requireApiUser } from "@/lib/auth/bearer";

/** Native bearer identity is verified again by Flowcy; provider keys stay in Flowcy. */
export async function flowcyMedia(request: Request, path: string, maximumBodyBytes = 1_000_000) {
  await requireApiUser(request);
  const authorization = request.headers.get("authorization");
  if (!authorization?.toLowerCase().startsWith("bearer "))
    return Response.json({ code: "unauthorized", error: "Native account sign-in required." }, { status: 401 });
  const base = new URL(process.env.FLOWCY_MEDIA_URL ?? "https://flowcy.dev");
  if (base.protocol !== "https:" && !(base.protocol === "http:" && ["localhost", "127.0.0.1"].includes(base.hostname))) throw new Error("FLOWCY_MEDIA_URL_REQUIRES_HTTPS");
  const headers = new Headers({ authorization, "x-flowcy-require-subscription": "true", accept: "application/json", "content-type": "application/json" });
  for (const name of ["accept-language", "idempotency-key", "x-client-platform", "x-client-version"]) {
    const value = request.headers.get(name);
    if (value) headers.set(name, value);
  }
  const body = request.method === "GET" ? undefined : await request.text();
  if (body && Buffer.byteLength(body) > maximumBodyBytes) return Response.json({ error: "Use presigned S3 uploads for media inputs." }, { status: 413 });
  const target = new URL(path, base);
  const response = await fetch(target, { method: request.method, headers,
    body,
    signal: AbortSignal.any([request.signal, AbortSignal.timeout(295000)]), redirect: "error", cache: "no-store" });
  const resultHeaders = new Headers({ "Cache-Control": "private, no-store", "Content-Type": response.headers.get("content-type") ?? "application/json" });
  for (const name of ["retry-after", "www-authenticate"]) { const value = response.headers.get(name); if (value) resultHeaders.set(name, value); }
  return new Response(response.body, { status: response.status, headers: resultHeaders });
}
