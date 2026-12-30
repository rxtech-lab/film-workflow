import { beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

type Row = Record<string, unknown> & { id: string };
const store = vi.hoisted(() => ({
  user: { id: "user-1", name: "", email: "", roles: [] as string[] } as { id: string; name: string; email: string; roles: string[] } | null,
  sessions: new Map<string, Record<string, unknown>>(),
  accounts: new Map<string, Record<string, unknown> & { id: string }>(),
  publications: new Map<string, Record<string, unknown> & { id: string }>(),
  metrics: [] as Record<string, unknown>[],
  reports: new Map<string, Record<string, unknown>>(),
  objects: new Map<string, Uint8Array>(),
}));

vi.mock("@/lib/auth", () => ({ getCurrentUser: async () => store.user, isAdmin: () => false }));
vi.mock("next/server", () => ({ after: vi.fn() }));
vi.mock("@/lib/storage/s3", () => ({
  PUBLISH_VIDEO_MAX_BYTES: 5_000_000_000,
  PUBLISH_THUMBNAIL_MAX_BYTES: 2 * 1024 * 1024,
  publishObjectKey: (user: string, id: string, role: string, extension: string) => `publish/${user}/${id}/${role}.${extension}`,
  createPresignedUpload: async (input: { key: string; contentType: string; sizeBytes: number; maxBytes: number }) => {
    if (input.sizeBytes > input.maxBytes) throw new Error("INVALID_UPLOAD_SIZE");
    return { uploadURL: `https://storage.test/${input.key}`, objectKey: input.key, headers: { "Content-Type": input.contentType }, expiresAt: new Date(0) };
  },
  objectSize: async (key: string) => store.objects.get(key)?.byteLength ?? null,
  getObjectRange: async (key: string, start: number, end: number) => store.objects.get(key)!.slice(start, end + 1),
  getObjectBytes: async (key: string) => ({ bytes: Buffer.from(store.objects.get(key)!), contentType: "image/jpeg" }),
  deleteObject: async (key: string) => { store.objects.delete(key); },
  objectDownloadURL: async (key: string) => `https://storage.test/${key}`,
}));
vi.mock("@/lib/social/repository", () => {
  const patch = (id: string, changes: Record<string, unknown>) => {
    const row = store.publications.get(id);
    if (!row) return null;
    Object.assign(row, changes, { updatedAt: new Date() });
    return { ...row };
  };
  return {
    insertOauthSession: async (row: { stateHash: string }) => { store.sessions.set(row.stateHash, { ...row }); },
    parkOauthCode: async (stateHash: string, _platform: string, codeSealed: string, ticketHash: string) => {
      const row = store.sessions.get(stateHash);
      if (!row || row.ticketHash || (row.expiresAt as Date) < new Date()) return false;
      Object.assign(row, { codeSealed, ticketHash });
      return true;
    },
    takeOauthSession: async (input: { stateHash: string; ticketHash: string; userId: string }) => {
      const row = store.sessions.get(input.stateHash);
      if (!row || row.ticketHash !== input.ticketHash || row.userId !== input.userId) return null;
      store.sessions.delete(input.stateHash);
      return row;
    },
    upsertAccount: async (row: Row) => { store.accounts.set(row.id, { ...row }); return row; },
    listAccounts: async (userId: string) => [...store.accounts.values()].filter((row) => row.userId === userId),
    getAccount: async (userId: string, id: string) => { const row = store.accounts.get(id); return row?.userId === userId ? { ...row } : null; },
    accountForPublication: async (row: Row) => [...store.accounts.values()].find((account) => account.userId === row.userId && account.remoteAccountId === row.remoteAccountId) ?? null,
    updateAccount: async (id: string, changes: Record<string, unknown>) => { Object.assign(store.accounts.get(id)!, changes); },
    deleteAccount: async (userId: string, id: string) => { const row = store.accounts.get(id); if (row?.userId !== userId) return null; store.accounts.delete(id); return row; },
    insertPublication: async (row: Row) => {
      const full = { status: "awaiting_upload", uploadedBytes: 0, attempts: 0, insights: {}, lockedUntil: null, remoteId: null, uploadUrlSealed: null, publishedAt: null, lastSyncedAt: null, errorCode: null, warningCode: null, remoteVisibility: null, ...row };
      store.publications.set(row.id, full);
      return { ...full };
    },
    getPublication: async (userId: string, id: string) => { const row = store.publications.get(id); return row?.userId === userId ? { ...row } : null; },
    listPublications: async (userId: string) => [...store.publications.values()].filter((row) => row.userId === userId),
    updatePublication: async (id: string, changes: Record<string, unknown>) => patch(id, changes),
    deletePublication: async (userId: string, id: string) => { store.publications.delete(id); return { id, userId }; },
    markTransferring: async (id: string) => ["awaiting_upload", "failed"].includes(String(store.publications.get(id)?.status))
      ? patch(id, { status: "transferring", attempts: 0, errorCode: null, errorMessage: null, lockedUntil: null }) : null,
    lockPublication: async (id: string, until: Date) => {
      const row = store.publications.get(id);
      if (!row || !["transferring", "processing"].includes(String(row.status))) return null;
      if (row.lockedUntil && (row.lockedUntil as Date) > new Date()) return null;
      return patch(id, { lockedUntil: until });
    },
    abandonedPublications: async () => [],
    insertMetric: async (row: Record<string, unknown>) => { store.metrics.push(row); },
    listMetrics: async (id: string) => store.metrics.filter((row) => row.publicationId === id),
    latestMetrics: async (ids: string[]) => new Map(ids.flatMap((id) => { const last = store.metrics.filter((row) => row.publicationId === id).at(-1); return last ? [[id, last]] : []; })),
    listReports: async () => [...store.reports.values()],
    getReport: async (_user: string, subject: string) => store.reports.get(subject) ?? null,
    upsertReport: async (row: Record<string, unknown> & { subject: string }) => {
      const previous = store.reports.get(row.subject);
      const next = previous ? { ...previous, content: row.content, updatedAt: row.updatedAt, revision: Number(previous.revision) + 1 } : { ...row, revision: 1 };
      store.reports.set(row.subject, next);
      return next;
    },
  };
});

const scopes = "https://www.googleapis.com/auth/youtube.readonly https://www.googleapis.com/auth/youtube.upload https://www.googleapis.com/auth/yt-analytics.readonly";
const google = {
  scope: scopes,
  received: 0,
  uploadBodies: [] as { range: string; bytes: number }[],
  sessions: 0,
  resource: null as null | { snippet: Record<string, unknown>; status: Record<string, unknown> },
  uploadStatus: "processed",
  visibility: "public",
  views: 10,
  thumbnailStatus: 200,
  startStatus: 200,
  startReason: "",
  refreshError: "",
  exists: true,
  revoked: 0,
  analyticsStatus: 200,
};

function refuse(status: number, reason: string) {
  return Response.json({ error: { code: status, message: "refused", errors: [{ reason }] } }, { status });
}

/** A Google that behaves: it counts bytes and only finishes when all have come. */
async function fakeGoogle(input: string | URL | Request, init?: RequestInit): Promise<Response> {
  const url = new URL(String(input));
  if (url.pathname === "/revoke") { google.revoked += 1; return Response.json({}); }
  if (url.pathname === "/token") {
    const form = new URLSearchParams(String(init?.body));
    if (form.get("grant_type") === "refresh_token" && google.refreshError) return Response.json({ error: google.refreshError }, { status: 400 });
    return Response.json({ access_token: "access-token", refresh_token: "refresh-token", expires_in: 3600, scope: google.scope });
  }
  if (url.pathname === "/youtube/v3/channels") return Response.json({ items: [{ id: "channel-1", snippet: { title: "My channel", customUrl: "@mine" } }] });
  if (url.pathname === "/upload/youtube/v3/videos") {
    if (google.startStatus !== 200) return refuse(google.startStatus, google.startReason);
    google.sessions += 1;
    google.resource = JSON.parse(String(init?.body));
    return new Response(null, { status: 200, headers: { Location: "https://upload.test/session" } });
  }
  if (url.host === "upload.test") {
    const range = new Headers(init?.headers).get("content-range")!;
    const total = Number(range.split("/")[1]);
    const match = /bytes (\d+)-(\d+)\//.exec(range);
    if (match) {
      expect(Number(match[1])).toBe(google.received);
      google.uploadBodies.push({ range, bytes: (init?.body as Uint8Array).byteLength });
      google.received = Number(match[2]) + 1;
    }
    if (google.received >= total) return Response.json({ id: "video-1" });
    return new Response(null, { status: 308, headers: google.received ? { Range: `bytes=0-${google.received - 1}` } : {} });
  }
  if (url.pathname === "/upload/youtube/v3/thumbnails/set") return google.thumbnailStatus === 200 ? Response.json({}) : refuse(google.thumbnailStatus, "forbidden");
  if (url.pathname === "/youtube/v3/videos") {
    return Response.json({ items: google.exists ? [{ status: { uploadStatus: google.uploadStatus, privacyStatus: google.visibility }, statistics: { viewCount: String(google.views), likeCount: "2", commentCount: "0" } }] : [] });
  }
  if (url.pathname === "/v2/reports") {
    if (google.analyticsStatus !== 200) return refuse(google.analyticsStatus, "forbidden");
    if (url.searchParams.get("dimensions") === "elapsedVideoTimeRatio") return Response.json({ columnHeaders: [{ name: "elapsedVideoTimeRatio" }, { name: "audienceWatchRatio" }], rows: [[0.01, 1.1], [0.5, 0.4]] });
    if (url.searchParams.get("dimensions")) return Response.json({ columnHeaders: [{ name: "insightTrafficSourceType" }, { name: "views" }], rows: [["YT_SEARCH", 7]] });
    return Response.json({ columnHeaders: ["estimatedMinutesWatched", "averageViewDuration", "averageViewPercentage", "shares", "subscribersGained"].map((name) => ({ name })), rows: [[12, 30, 45.5, 1, 3]] });
  }
  throw new Error(`Unexpected request: ${url}`);
}

const request = (path: string, body?: unknown, method = body === undefined ? "GET" : "POST") => new Request(`http://localhost:3000${path}`, { method, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
const params = <T extends Record<string, string>>(value: T) => ({ params: Promise.resolve(value) });
const fields = { title: "A day in Kyoto", description: "Temples and rain.", tags: ["kyoto", "travel vlog"], visibility: "public", category: "19", made_for_kids: false, synthetic_media: false };

async function connect() {
  const { startSignIn, acceptCallback, finishSignIn } = await import("@/lib/social/accounts");
  const { state, url } = await startSignIn("user-1", "youtube", "http://localhost:3000/api/oauth/youtube/callback");
  const back = new URL(await acceptCallback("youtube", new URLSearchParams({ state, code: "the-code" })));
  const ticket = back.searchParams.get("ticket")!;
  return { state, url: new URL(url), back, ticket, finish: (user = "user-1") => finishSignIn(user, "youtube", state, ticket) };
}

async function create(bytes = 40 * 1024 * 1024, extra: Record<string, unknown> = {}) {
  const account = await (await connect()).finish();
  const { POST } = await import("@/app/api/v1/social/publications/route");
  const response = await POST(request("/api/v1/social/publications", { account_id: account.id, fields, duration_seconds: 60, language: "en", video: { content_type: "video/mp4", size_bytes: bytes }, thumbnail: { content_type: "image/jpeg", size_bytes: 3 }, ...extra }));
  const body = await response.json();
  if (response.status === 201) {
    const row = store.publications.get(body.publication.id)!;
    store.objects.set(row.videoKey as string, new Uint8Array(bytes));
    store.objects.set(row.thumbnailKey as string, new Uint8Array(3));
  }
  return { response, body, id: body.publication?.id as string };
}

async function start(id: string) {
  const { POST } = await import("@/app/api/v1/social/publications/[id]/start/route");
  return POST(request(`/api/v1/social/publications/${id}/start`, {}), params({ id }));
}

const advance = async (id: string) => {
  const { advancePublication } = await import("@/lib/social/publications");
  store.publications.get(id)!.lockedUntil = null;
  await advancePublication(id);
  return store.publications.get(id)!;
};

beforeEach(() => {
  vi.stubGlobal("fetch", vi.fn(fakeGoogle));
  vi.spyOn(console, "error").mockImplementation(() => undefined);
  vi.stubEnv("YOUTUBE_OAUTH_CLIENT_ID", "client-id");
  vi.stubEnv("YOUTUBE_OAUTH_CLIENT_SECRET", "client-secret");
  vi.stubEnv("SOCIAL_TOKEN_SECRET", "test-secret");
  store.user = { id: "user-1", name: "", email: "", roles: [] };
  for (const map of [store.sessions, store.accounts, store.publications, store.reports, store.objects]) map.clear();
  store.metrics.length = 0;
  Object.assign(google, { scope: scopes, received: 0, uploadBodies: [], sessions: 0, resource: null, uploadStatus: "processed", visibility: "public", views: 10, thumbnailStatus: 200, startStatus: 200, startReason: "", refreshError: "", exists: true, revoked: 0, analyticsStatus: 200 });
});

describe("token encryption", () => {
  it("opens only for the owner it was sealed for", async () => {
    const { seal, unseal } = await import("@/lib/social/crypto");
    const sealed = seal("secret-token", "account:user-1");
    expect(sealed).not.toContain("secret-token");
    expect(unseal(sealed, "account:user-1")).toBe("secret-token");
    expect(() => unseal(sealed, "account:user-2")).toThrow("SOCIAL_TOKEN_UNREADABLE");
    vi.stubEnv("SOCIAL_TOKEN_SECRET", "another-secret");
    expect(() => unseal(sealed, "account:user-1")).toThrow("SOCIAL_TOKEN_UNREADABLE");
  });
});

describe("connecting a channel", () => {
  it("asks for upload and analytics with PKCE and never exposes the client secret", async () => {
    const { url } = await connect();
    expect(url.host).toBe("accounts.google.com");
    expect(url.searchParams.get("scope")).toBe(scopes);
    expect(url.searchParams.get("code_challenge_method")).toBe("S256");
    expect(url.searchParams.get("access_type")).toBe("offline");
    expect(url.href).not.toContain("client-secret");
  });

  it("hands the app a ticket rather than the code, and stores sealed tokens", async () => {
    const { back, finish } = await connect();
    expect(back.protocol).toBe("filmstudio-social:");
    expect(back.href).not.toContain("the-code");
    await finish();
    const account = [...store.accounts.values()][0];
    expect(account).toMatchObject({ remoteAccountId: "channel-1", handle: "@mine", status: "active" });
    expect(JSON.stringify(account)).not.toContain("access-token");
    expect(JSON.stringify(account)).not.toContain("refresh-token");
  });

  it("refuses another person's ticket, a reused ticket and a replayed callback", async () => {
    const { acceptCallback } = await import("@/lib/social/accounts");
    const { state, finish } = await connect();
    await expect(finish("user-2")).rejects.toThrow("SOCIAL_SESSION_EXPIRED");
    expect(new URL(await acceptCallback("youtube", new URLSearchParams({ state, code: "other" }))).searchParams.get("error")).toBe("expired");
    await finish();
    await expect(finish()).rejects.toThrow("SOCIAL_SESSION_EXPIRED");
  });

  it("reports a cancelled sign-in", async () => {
    const { acceptCallback } = await import("@/lib/social/accounts");
    expect(new URL(await acceptCallback("youtube", new URLSearchParams({ state: "s", error: "access_denied" }))).searchParams.get("error")).toBe("cancelled");
  });

  it("does not keep a channel that granted only part of the access", async () => {
    google.scope = scopes.split(" ")[0];
    await expect((await connect()).finish()).rejects.toThrow("SOCIAL_MISSING_SCOPES");
    expect(store.accounts.size).toBe(0);
    expect(google.revoked).toBe(1);
  });

  it("lists channels without any token and revokes on disconnect", async () => {
    const account = await (await connect()).finish();
    const { GET } = await import("@/app/api/v1/social/platforms/route");
    const text = await (await GET(request("/api/v1/social/platforms"))).text();
    expect(JSON.parse(text).platforms[0]).toMatchObject({ id: "youtube", available: true, accounts: [{ title: "My channel" }] });
    expect(text.toLowerCase()).not.toContain("token");
    const { DELETE } = await import("@/app/api/v1/social/accounts/[id]/route");
    expect((await DELETE(request("/x", undefined, "DELETE"), params({ id: account.id }))).status).toBe(200);
    expect(store.accounts.size).toBe(0);
    expect(google.revoked).toBe(1);
  });

  it("asks to reconnect when Google withdrew access", async () => {
    const { accessTokenFor } = await import("@/lib/social/accounts");
    const account = await (await connect()).finish();
    google.refreshError = "invalid_grant";
    await expect(accessTokenFor({ ...account, accessTokenExpiresAt: new Date(0) })).rejects.toThrow("SOCIAL_RECONNECT");
    expect(store.accounts.get(account.id)!.status).toBe("needs_reconnect");
  });
});

describe("the details form", () => {
  it("orders every field and marks which ones AI can fill in", async () => {
    const { publishForm } = await import("@/lib/social/form-schema");
    const form = publishForm("youtube");
    expect([...form["x-order"]].sort()).toEqual(Object.keys(form.properties).sort());
    expect(form.properties.title["x-generate"]).toBe("text");
    expect(form.properties.thumbnail["x-generate"]).toBe("image");
    expect(form.properties.made_for_kids["x-generate"]).toBeUndefined();
    expect(publishForm("youtube", "zh-Hans").properties.title.title).toBe("标题");
  });

  it("explains each field YouTube would refuse", async () => {
    const { response, body } = await create(100, { fields: { ...fields, title: "x".repeat(101), description: "a <b>", tags: ["y".repeat(501)], visibility: "friends" } });
    expect(response.status).toBe(422);
    expect(Object.keys(body.fields).sort()).toEqual(["description", "tags", "title", "visibility"]);
    expect(store.publications.size).toBe(0);
  });

  it("counts quotes around tags with spaces, and bytes in descriptions", async () => {
    const { parsePublishFields, youtubeTagLength } = await import("@/lib/social/form-schema");
    expect(youtubeTagLength(["kyoto", "travel vlog"])).toBe(5 + 1 + 13);
    expect(parsePublishFields("youtube", { ...fields, description: "字".repeat(1667) }, "en").ok).toBe(false);
    expect(parsePublishFields("youtube", { ...fields, tags: ["#kyoto", "kyoto", " "] }, "en")).toMatchObject({ ok: true, fields: { tags: ["kyoto"] } });
  });
});

describe("publishing", () => {
  it("waits for the file, sends it in order, sets the thumbnail and clears storage", async () => {
    const { id, body } = await create();
    expect(body.uploads.video.url).toContain("https://storage.test/");
    expect(JSON.stringify(body)).not.toContain("upload.test");
    expect((await start(id)).status).toBe(200);
    const row = await advance(id);
    expect(row).toMatchObject({ status: "processing", remoteId: "video-1", videoKey: null, warningCode: null });
    expect(google.uploadBodies.map((part) => part.bytes)).toEqual([16, 16, 8].map((mb) => mb * 1024 * 1024));
    expect(google.resource).toMatchObject({ snippet: { title: fields.title, categoryId: "19", defaultLanguage: "en" }, status: { privacyStatus: "public", selfDeclaredMadeForKids: false } });
    expect((await advance(id)).status).toBe("published");
    expect(store.objects.size).toBe(1);
  });

  it("does not start while the upload is incomplete", async () => {
    const { id } = await create();
    store.objects.set(store.publications.get(id)!.videoKey as string, new Uint8Array(5));
    const response = await start(id);
    expect(response.status).toBe(409);
    expect((await response.json()).code).toBe("video_missing");
    expect(google.sessions).toBe(0);
  });

  it("carries on after an interruption without sending a second video", async () => {
    const { seal } = await import("@/lib/social/crypto");
    const { id } = await create();
    await start(id);
    Object.assign(store.publications.get(id)!, { uploadUrlSealed: seal("https://upload.test/session", `upload:${id}`), uploadedBytes: 0 });
    google.received = 16 * 1024 * 1024;
    expect((await advance(id)).remoteId).toBe("video-1");
    expect(google.sessions).toBe(0);
    expect(google.uploadBodies).toHaveLength(2);
  });

  it("recognises a finished upload whose answer was lost", async () => {
    const { seal } = await import("@/lib/social/crypto");
    const { id } = await create();
    await start(id);
    Object.assign(store.publications.get(id)!, { uploadUrlSealed: seal("https://upload.test/session", `upload:${id}`) });
    google.received = 40 * 1024 * 1024;
    expect((await advance(id)).remoteId).toBe("video-1");
    expect(google.uploadBodies).toHaveLength(0);
  });

  it("keeps the video when only the thumbnail is refused", async () => {
    google.thumbnailStatus = 403;
    const { id } = await create(1000);
    await start(id);
    expect(await advance(id)).toMatchObject({ status: "processing", remoteId: "video-1", warningCode: "thumbnail" });
  });

  it("retries an outage with a pause, and stops at a refusal with a reason", async () => {
    google.startStatus = 503;
    const { id } = await create(1000);
    await start(id);
    const waiting = await advance(id);
    expect(waiting).toMatchObject({ status: "transferring", attempts: 1 });
    expect((waiting.lockedUntil as Date).getTime()).toBeGreaterThan(Date.now());
    Object.assign(google, { startStatus: 403, startReason: "quotaExceeded" });
    expect(await advance(id)).toMatchObject({ status: "failed", errorCode: "quota" });
    const { wirePublication } = await import("@/lib/social/wire");
    expect(await wirePublication(store.publications.get(id) as never, "en")).toMatchObject({ can_retry: true, error: { code: "quota" } });
    google.startStatus = 200;
    await start(id);
    expect((await advance(id)).remoteId).toBe("video-1");
  });

  it("lets one worker at a time send a video", async () => {
    const { advancePublication } = await import("@/lib/social/publications");
    const { id } = await create();
    await start(id);
    await Promise.all([advancePublication(id), advancePublication(id)]);
    expect(google.sessions).toBe(1);
  });

  it("keeps one person's videos away from another", async () => {
    const { id } = await create(1000);
    store.user = { id: "user-2", name: "", email: "", roles: [] };
    const { GET } = await import("@/app/api/v1/social/publications/[id]/route");
    expect((await GET(request("/x"), params({ id }))).status).toBe(404);
    expect((await start(id)).status).toBe(404);
    store.user = null;
    expect((await start(id)).status).toBe(401);
  });
});

describe("analytics and reports", () => {
  async function published() {
    const { id } = await create(1000);
    await start(id);
    await advance(id);
    await advance(id);
    return id;
  }
  const sync = async (id: string) => {
    const { syncPublication } = await import("@/lib/social/analytics");
    await syncPublication({ ...store.publications.get(id)! } as never);
  };

  it("records readings, skips unchanged ones and keeps retention and traffic", async () => {
    const id = await published();
    await sync(id);
    await sync(id);
    expect(store.metrics).toHaveLength(1);
    expect(store.metrics[0]).toMatchObject({ views: 10, likes: 2, comments: 0, watchMinutes: 12, averageViewPercent: 45.5 });
    google.views = 25;
    google.analyticsStatus = 403;
    await sync(id);
    expect(store.metrics.at(-1)).toMatchObject({ views: 25, watchMinutes: 12 });
    expect(store.publications.get(id)!.insights).toMatchObject({ retention: [{ ratio: 0.01, watching: 1.1 }, { ratio: 0.5, watching: 0.4 }], traffic: [{ source: "YT_SEARCH", views: 7 }] });
  });

  it("stops following a video that was deleted on YouTube", async () => {
    const id = await published();
    google.exists = false;
    await sync(id);
    expect(store.publications.get(id)).toMatchObject({ status: "removed", nextSyncAt: null });
    expect(store.metrics).toHaveLength(0);
  });

  it("reads new videos more often than old ones", async () => {
    const { nextSync } = await import("@/lib/social/analytics");
    const now = new Date("2026-12-30T00:00:00Z");
    const hours = (days: number) => (nextSync(new Date(now.getTime() - days * 86_400_000), now).getTime() - now.getTime()) / 3_600_000;
    expect([0, 5, 30, 100].map(hours)).toEqual([1, 3, 12, 24]);
  });

  it("updates the same report and says when newer numbers have come in", async () => {
    const id = await published();
    await sync(id);
    const { PUT } = await import("@/app/api/v1/social/publications/[id]/report/route");
    const content = { headline: "Strong start", summary: "It opened well.", suggestions: [{ target: "nonsense", title: "Cut the pause", detail: "Trim it.", start_seconds: 12 }] };
    const through = (store.metrics.at(-1)!.capturedAt as Date).toISOString();
    const write = async () => (await (await PUT(request("/x", { content, metrics_through: through }, "PUT"), params({ id }))).json()).report;
    expect(await write()).toMatchObject({ revision: 1, content: { suggestions: [{ target: "other" }] } });
    expect((await write()).revision).toBe(2);
    expect(store.reports.size).toBe(1);

    const { GET } = await import("@/app/api/v1/social/publications/route");
    const outdated = async () => (await (await GET(request("/x"))).json()).publications[0].report_outdated;
    expect(await outdated()).toBe(false);
    await new Promise((resolve) => setTimeout(resolve, 5));
    google.views = 99;
    await sync(id);
    expect(await outdated()).toBe(true);
    expect((await PUT(request("/x", { content: { headline: "" } }, "PUT"), params({ id }))).status).toBe(400);
  });
});
