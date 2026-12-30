import "server-only";

const GOOGLE = "https://www.googleapis.com";
const ANALYTICS = "https://youtubeanalytics.googleapis.com/v2/reports";
const SCOPE = `${GOOGLE}/auth/`;

export const youtubeScopes = {
  read: `${SCOPE}youtube.readonly`,
  upload: `${SCOPE}youtube.upload`,
  analytics: `${SCOPE}yt-analytics.readonly`,
} as const;

/** A refusal from Google, with the machine-readable reason it gave. */
export class YouTubeError extends Error {
  constructor(readonly status: number, readonly reason: string, readonly detail: string) {
    super(`YOUTUBE_${status}:${reason}`);
    this.name = "YouTubeError";
  }

  /** Worth trying again later without anybody changing anything. */
  get transient() {
    return this.status === 429 || this.status >= 500 || ["backendError", "rateLimitExceeded", "userRateLimitExceeded"].includes(this.reason);
  }
}

function credentials() {
  const id = process.env.YOUTUBE_OAUTH_CLIENT_ID?.trim();
  const secret = process.env.YOUTUBE_OAUTH_CLIENT_SECRET?.trim();
  if (!id || !secret) throw new Error("SOCIAL_NOT_CONFIGURED:YOUTUBE_OAUTH_CLIENT_ID");
  return { id, secret };
}

async function failure(response: Response) {
  const text = await response.text().catch(() => "");
  let reason = "unknown";
  let detail = "";
  try {
    const body = JSON.parse(text) as { error?: string | { message?: string; status?: string; errors?: { reason?: string }[] }; error_description?: string };
    if (typeof body.error === "string") {
      reason = body.error;
      detail = body.error_description ?? "";
    } else if (body.error) {
      reason = body.error.errors?.[0]?.reason ?? body.error.status ?? reason;
      detail = body.error.message ?? "";
    }
  } catch { /* An HTML error page has nothing to add to the status. */ }
  return new YouTubeError(response.status, reason, detail.replace(/<[^>]*>/g, "").slice(0, 400));
}

async function json<T>(url: string | URL, init: RequestInit): Promise<T> {
  const response = await fetch(url, { ...init, cache: "no-store", signal: AbortSignal.timeout(30_000) });
  if (!response.ok) throw await failure(response);
  return await response.json() as T;
}

function bearer(token: string) {
  return { Authorization: `Bearer ${token}` };
}

// MARK: - Sign-in

export function authorizeURL(input: { state: string; codeChallenge: string; redirectUri: string }) {
  const url = new URL("https://accounts.google.com/o/oauth2/v2/auth");
  url.search = new URLSearchParams({
    client_id: credentials().id,
    redirect_uri: input.redirectUri,
    response_type: "code",
    scope: Object.values(youtubeScopes).join(" "),
    state: input.state,
    code_challenge: input.codeChallenge,
    code_challenge_method: "S256",
    // Offline access plus consent is what makes Google return a refresh token every time.
    access_type: "offline",
    prompt: "select_account consent",
  }).toString();
  return url.toString();
}

export type TokenSet = { accessToken: string; refreshToken: string | null; expiresAt: Date; scopes: string[] };

async function token(parameters: Record<string, string>): Promise<TokenSet> {
  const { id, secret } = credentials();
  const body = await json<{ access_token?: string; refresh_token?: string; expires_in?: number; scope?: string }>("https://oauth2.googleapis.com/token", {
    method: "POST",
    body: new URLSearchParams({ ...parameters, client_id: id, client_secret: secret }),
  });
  if (!body.access_token) throw new YouTubeError(502, "missingToken", "");
  return {
    accessToken: body.access_token,
    refreshToken: body.refresh_token ?? null,
    expiresAt: new Date(Date.now() + (body.expires_in ?? 3600) * 1000),
    scopes: body.scope?.split(/\s+/).filter(Boolean) ?? [],
  };
}

export function exchangeCode(input: { code: string; verifier: string; redirectUri: string }) {
  return token({ grant_type: "authorization_code", code: input.code, code_verifier: input.verifier, redirect_uri: input.redirectUri });
}

export function refreshAccessToken(refreshToken: string) {
  return token({ grant_type: "refresh_token", refresh_token: refreshToken });
}

/** Best effort: a token Google already forgot answers with an error that changes nothing here. */
export async function revokeToken(value: string) {
  await fetch("https://oauth2.googleapis.com/revoke", {
    method: "POST",
    body: new URLSearchParams({ token: value }),
    signal: AbortSignal.timeout(10_000),
  }).catch(() => undefined);
}

export async function ownChannel(accessToken: string) {
  const url = `${GOOGLE}/youtube/v3/channels?part=snippet&mine=true`;
  const body = await json<{ items?: { id: string; snippet: { title: string; customUrl?: string; thumbnails?: { default?: { url?: string } } } }[] }>(url, { headers: bearer(accessToken) });
  const channel = body.items?.[0];
  if (!channel) throw new Error("SOCIAL_NO_CHANNEL");
  return {
    id: channel.id,
    title: channel.snippet.title,
    handle: channel.snippet.customUrl ?? null,
    avatarUrl: channel.snippet.thumbnails?.default?.url ?? null,
  };
}

// MARK: - Uploading

export type VideoResource = {
  snippet: { title: string; description: string; tags: string[]; categoryId: string; defaultLanguage?: string };
  status: { privacyStatus: string; selfDeclaredMadeForKids: boolean; containsSyntheticMedia: boolean };
};

/** Opens a resumable upload and returns the address the bytes go to. */
export async function startUpload(accessToken: string, resource: VideoResource, video: { type: string; sizeBytes: number }) {
  const response = await fetch(`${GOOGLE}/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status`, {
    method: "POST",
    headers: {
      ...bearer(accessToken),
      "Content-Type": "application/json; charset=UTF-8",
      "X-Upload-Content-Type": video.type,
      "X-Upload-Content-Length": String(video.sizeBytes),
    },
    body: JSON.stringify(resource),
    signal: AbortSignal.timeout(30_000),
  });
  if (!response.ok) throw await failure(response);
  const location = response.headers.get("location");
  if (!location) throw new YouTubeError(502, "missingUploadLocation", "");
  return location;
}

export type UploadProgress = { state: "partial"; received: number } | { state: "complete"; videoId: string } | { state: "expired" };

async function uploadProgress(response: Response): Promise<UploadProgress> {
  if (response.status === 308) {
    // "bytes=0-1234"; no Range header at all means nothing has arrived yet.
    const last = /(\d+)\s*$/.exec(response.headers.get("range") ?? "")?.[1];
    return { state: "partial", received: last === undefined ? 0 : Number(last) + 1 };
  }
  if (response.status === 404 || response.status === 410) return { state: "expired" };
  if (!response.ok) throw await failure(response);
  const body = await response.json() as { id?: string };
  if (!body.id) throw new YouTubeError(502, "missingVideoId", "");
  return { state: "complete", videoId: body.id };
}

/** Asks how much arrived. Also how a finished upload whose answer got lost is recognised. */
export async function queryUpload(uploadURL: string, totalBytes: number) {
  return uploadProgress(await fetch(uploadURL, {
    method: "PUT",
    headers: { "Content-Range": `bytes */${totalBytes}`, "Content-Length": "0" },
    redirect: "manual",
    signal: AbortSignal.timeout(30_000),
  }));
}

export async function uploadChunk(uploadURL: string, chunk: Uint8Array<ArrayBuffer>, start: number, totalBytes: number) {
  return uploadProgress(await fetch(uploadURL, {
    method: "PUT",
    headers: { "Content-Range": `bytes ${start}-${start + chunk.byteLength - 1}/${totalBytes}` },
    body: chunk,
    redirect: "manual",
    signal: AbortSignal.timeout(120_000),
  }));
}

export async function setThumbnail(accessToken: string, videoId: string, image: Uint8Array<ArrayBuffer>, type: string) {
  await json(`${GOOGLE}/upload/youtube/v3/thumbnails/set?uploadType=media&videoId=${encodeURIComponent(videoId)}`, {
    method: "POST",
    headers: { ...bearer(accessToken), "Content-Type": type },
    body: image,
  });
}

// MARK: - Reading back

function count(value: unknown) {
  const number = typeof value === "string" || typeof value === "number" ? Number(value) : Number.NaN;
  return Number.isFinite(number) && number >= 0 ? number : null;
}

export type VideoState = {
  uploadStatus: string;
  reason: string | null;
  visibility: string | null;
  views: number | null;
  likes: number | null;
  comments: number | null;
};

/** Null when the video no longer exists on the channel. */
export async function videoState(accessToken: string, videoId: string): Promise<VideoState | null> {
  const url = `${GOOGLE}/youtube/v3/videos?part=status,statistics&id=${encodeURIComponent(videoId)}`;
  const body = await json<{ items?: { status?: { uploadStatus?: string; failureReason?: string; rejectionReason?: string; privacyStatus?: string }; statistics?: Record<string, string> }[] }>(url, { headers: bearer(accessToken) });
  const video = body.items?.[0];
  if (!video) return null;
  return {
    uploadStatus: video.status?.uploadStatus ?? "uploaded",
    reason: video.status?.failureReason ?? video.status?.rejectionReason ?? null,
    visibility: video.status?.privacyStatus ?? null,
    views: count(video.statistics?.viewCount),
    likes: count(video.statistics?.likeCount),
    comments: count(video.statistics?.commentCount),
  };
}

type AnalyticsTable = { columnHeaders?: { name: string }[]; rows?: (string | number)[][] };

async function analytics(accessToken: string, videoId: string, since: Date, query: Record<string, string>) {
  const day = (date: Date) => date.toISOString().slice(0, 10);
  const url = new URL(ANALYTICS);
  url.search = new URLSearchParams({
    ids: "channel==MINE",
    filters: `video==${videoId}`,
    startDate: day(new Date(since.getTime() - 86_400_000)),
    endDate: day(new Date()),
    ...query,
  }).toString();
  const table = await json<AnalyticsTable>(url, { headers: bearer(accessToken) });
  const names = table.columnHeaders?.map((column) => column.name) ?? [];
  return (table.rows ?? []).map((row) => Object.fromEntries(names.map((name, index) => [name, row[index]])));
}

/**
 * Watch time, retention and traffic. YouTube works these out a day or two
 * behind the public counters, so empty answers are normal for a new video and
 * a failed one never blocks the counters.
 */
export async function videoAnalytics(accessToken: string, videoId: string, publishedAt: Date) {
  const ask = (query: Record<string, string>) => analytics(accessToken, videoId, publishedAt, query).catch((cause: unknown) => {
    console.error("YouTube Analytics query failed", { reason: cause instanceof Error ? cause.message : "unknown" });
    return null;
  });
  const [totals, retention, traffic] = await Promise.all([
    ask({ metrics: "estimatedMinutesWatched,averageViewDuration,averageViewPercentage,shares,subscribersGained" }),
    ask({ metrics: "audienceWatchRatio", dimensions: "elapsedVideoTimeRatio" }),
    ask({ metrics: "views", dimensions: "insightTrafficSourceType", sort: "-views" }),
  ]);
  const total = totals?.[0];
  return {
    watchMinutes: count(total?.estimatedMinutesWatched),
    averageViewSeconds: count(total?.averageViewDuration),
    averageViewPercent: count(total?.averageViewPercentage),
    shares: count(total?.shares),
    subscribersGained: count(total?.subscribersGained),
    retention: retention?.flatMap((row) => {
      const ratio = count(row.elapsedVideoTimeRatio);
      const watching = count(row.audienceWatchRatio);
      return ratio === null || watching === null ? [] : [{ ratio, watching }];
    }) ?? null,
    traffic: traffic?.flatMap((row) => {
      const views = count(row.views);
      return views === null ? [] : [{ source: String(row.insightTrafficSourceType), views }];
    }) ?? null,
  };
}
