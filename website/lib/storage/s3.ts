import "server-only";

import {
  DeleteObjectCommand,
  GetObjectCommand,
  HeadObjectCommand,
  PutObjectCommand,
  S3Client,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";

const MAX_UPLOAD_BYTES = 300 * 1024 * 1024;
const DEFAULT_PRESIGN_TTL_SECONDS = 15 * 60;

type StorageConfig = {
  bucket: string;
  publicURL: string | null;
  presignTTLSeconds: number;
};

let client: S3Client | null = null;

function required(name: string) {
  const value = process.env[name]?.trim();
  if (!value) throw new Error(`STORAGE_NOT_CONFIGURED:${name}`);
  return value;
}

function config(): StorageConfig {
  const rawTTL = Number(process.env.S3_PRESIGN_TTL_SECONDS ?? DEFAULT_PRESIGN_TTL_SECONDS);
  return {
    bucket: required("S3_BUCKET"),
    publicURL: process.env.S3_PUBLIC_URL?.trim().replace(/\/+$/, "") || null,
    presignTTLSeconds: Number.isFinite(rawTTL) && rawTTL > 0
      ? Math.min(60 * 60, Math.floor(rawTTL))
      : DEFAULT_PRESIGN_TTL_SECONDS,
  };
}

// The SDK treats any path on the endpoint as a key prefix, so an endpoint that already names the
// bucket writes objects to `<bucket>/<key>`. publicObjectURL() has no such prefix, so every public
// URL would 404 while uploads silently succeed. Drop the segment when it duplicates the bucket.
function endpoint() {
  const configured = required("S3_ENDPOINT").replace(/\/+$/, "");
  const bucketSuffix = `/${required("S3_BUCKET")}`;
  return configured.endsWith(bucketSuffix) ? configured.slice(0, -bucketSuffix.length) : configured;
}

function s3() {
  if (client) return client;
  client = new S3Client({
    region: process.env.S3_REGION?.trim() || "auto",
    endpoint: endpoint(),
    forcePathStyle: process.env.S3_PATH_STYLE?.trim().toLowerCase() === "true",
    // The upload body is sent later by the native app. Avoid signing the
    // empty-body CRC32 that recent AWS SDK releases add by default.
    requestChecksumCalculation: "WHEN_REQUIRED",
    credentials: {
      accessKeyId: required("S3_ACCESS_KEY_ID"),
      secretAccessKey: required("S3_SECRET_ACCESS_KEY"),
    },
  });
  return client;
}

function encodedKey(key: string) {
  return key.split("/").map(encodeURIComponent).join("/");
}

function safeFilename(filename: string) {
  const normalized = filename.normalize("NFKC").replace(/[^a-zA-Z0-9._-]/g, "_");
  return normalized.replace(/^\.+/, "").slice(-120) || "upload";
}

export function publicObjectURL(key: string) {
  const publicURL = config().publicURL;
  if (!publicURL) return null;
  return `${publicURL}/${encodedKey(key)}`;
}

/**
 * A presigned PUT the client performs itself. The body is not sent here, so
 * the signature pins the content type and length the client promised.
 */
export async function createPresignedUpload(input: {
  key: string;
  contentType: string;
  sizeBytes: number;
  maxBytes?: number;
  metadata?: Record<string, string>;
}) {
  const limit = input.maxBytes ?? MAX_UPLOAD_BYTES;
  if (!Number.isInteger(input.sizeBytes) || input.sizeBytes <= 0 || input.sizeBytes > limit) {
    throw new Error("INVALID_UPLOAD_SIZE");
  }
  const storage = config();
  const metadataHeaders = Object.fromEntries(
    Object.entries(input.metadata ?? {}).map(([name, value]) => [`x-amz-meta-${name.toLowerCase()}`, value]),
  );
  const uploadURL = await getSignedUrl(
    s3(),
    new PutObjectCommand({
      Bucket: storage.bucket,
      Key: input.key,
      ContentType: input.contentType,
      ContentLength: input.sizeBytes,
      Metadata: input.metadata,
    }),
    {
      expiresIn: storage.presignTTLSeconds,
      // R2 does not persist metadata hoisted into query parameters. Keep it in
      // signed PUT headers so finalization can verify the account and slot.
      unhoistableHeaders: new Set(Object.keys(metadataHeaders)),
    },
  );
  return {
    uploadURL,
    objectKey: input.key,
    headers: {
      "Content-Type": input.contentType,
      "Content-Length": String(input.sizeBytes),
      ...metadataHeaders,
    },
    expiresAt: new Date(Date.now() + storage.presignTTLSeconds * 1000),
  };
}

// MARK: - Marketplace objects

export type MarketplaceAssetRole = "preview-image" | "preview-video" | "content";

export const marketplaceUploadLimits: Record<MarketplaceAssetRole, number> = {
  "preview-image": 20 * 1024 * 1024,
  "preview-video": 100 * 1024 * 1024,
  content: MAX_UPLOAD_BYTES,
};

export function marketplacePrefix(itemId: string) {
  return `marketplace/${itemId}/`;
}

export function marketplaceObjectKey(itemId: string, role: MarketplaceAssetRole, filename: string) {
  return `${marketplacePrefix(itemId)}${role}/${crypto.randomUUID()}-${safeFilename(filename)}`;
}

/** True when `key` is one of this item's own objects, so an admin form cannot point an item at another's file. */
export function isMarketplaceObject(itemId: string, key: string) {
  return key.startsWith(marketplacePrefix(itemId)) && !key.includes("..") && !key.includes("\\");
}

export async function putObject(input: { key: string; body: Buffer; contentType: string; metadata?: Record<string, string> }) {
  const storage = config();
  await s3().send(new PutObjectCommand({
    Bucket: storage.bucket,
    Key: input.key,
    Body: input.body,
    ContentType: input.contentType,
    ContentLength: input.body.length,
    Metadata: input.metadata,
  }));
  return { key: input.key, publicURL: publicObjectURL(input.key) };
}

export async function getObjectBytes(key: string, maximumBytes = MAX_UPLOAD_BYTES) {
  const storage = config();
  const head = await s3().send(new HeadObjectCommand({ Bucket: storage.bucket, Key: key }));
  if ((head.ContentLength ?? maximumBytes + 1) > maximumBytes) throw new Error("AUDIO_TOO_LARGE");
  const object = await s3().send(new GetObjectCommand({ Bucket: storage.bucket, Key: key }));
  if (!object.Body) throw new Error("STORAGE_OBJECT_EMPTY");
  const bytes = Buffer.from(await object.Body.transformToByteArray());
  if (bytes.length > maximumBytes) throw new Error("AUDIO_TOO_LARGE");
  return { bytes, contentType: object.ContentType || head.ContentType || "application/octet-stream" };
}

export async function deleteObject(key: string) {
  const storage = config();
  await s3().send(new DeleteObjectCommand({ Bucket: storage.bucket, Key: key }));
}

export async function objectDownloadURL(key: string) {
  const publicURL = publicObjectURL(key);
  if (publicURL) return publicURL;
  const storage = config();
  return getSignedUrl(
    s3(),
    new GetObjectCommand({ Bucket: storage.bucket, Key: key }),
    { expiresIn: storage.presignTTLSeconds },
  );
}

/** Bounded inspection used before attaching a marketplace upload. */
export async function inspectObject(key: string) {
  const storage = config();
  const head = await s3().send(new HeadObjectCommand({ Bucket: storage.bucket, Key: key }));
  const sample = await s3().send(new GetObjectCommand({ Bucket: storage.bucket, Key: key, Range: "bytes=0-511" }));
  return { metadata: head.Metadata ?? {}, sizeBytes: head.ContentLength ?? 0, contentType: head.ContentType ?? "application/octet-stream", header: await sample.Body?.transformToByteArray() ?? new Uint8Array() };
}

// MARK: - Publishing objects

/** One PUT can carry at most 5 GiB on S3 and R2; this stays just under. */
export const PUBLISH_VIDEO_MAX_BYTES = 5_000_000_000;
export const PUBLISH_THUMBNAIL_MAX_BYTES = 2 * 1024 * 1024;

export function publishObjectKey(userId: string, publicationId: string, role: "video" | "thumbnail", extension: string) {
  return `publish/${encodeURIComponent(userId)}/${publicationId}/${role}-${crypto.randomUUID()}.${extension}`;
}

/** The size of a stored object, or null when it was never uploaded. */
export async function objectSize(key: string) {
  try {
    const head = await s3().send(new HeadObjectCommand({ Bucket: config().bucket, Key: key }));
    return head.ContentLength ?? null;
  } catch (cause) {
    const status = (cause as { $metadata?: { httpStatusCode?: number } }).$metadata?.httpStatusCode;
    if (status === 404) return null;
    throw cause;
  }
}

/** Bytes `start` through `end`, inclusive. */
export async function getObjectRange(key: string, start: number, end: number) {
  const object = await s3().send(new GetObjectCommand({ Bucket: config().bucket, Key: key, Range: `bytes=${start}-${end}` }));
  if (!object.Body) throw new Error("STORAGE_OBJECT_EMPTY");
  return new Uint8Array(await object.Body.transformToByteArray());
}
