import { createArchive, loadLibrary, projectName } from "@/lib/film/northbound";

// Eleven room compositions use live monitor feeds with MotionSwift 1.6.0 or newer.
const revision = "1e9f296e39ef38a95cacb5374a2e1b686aa11e8e667ce8e3271eb9eaf41e7581";
let library: ReturnType<typeof loadLibrary> | undefined;

export async function GET(request: Request) {
  // Older homepage links still send an extension hint. Both download the current format.
  const extension = new URL(request.url).searchParams.get("extension") ?? "flowcycut";
  if (extension !== "flowcycut" && extension !== "rxfilmstudio") {
    return Response.json({ error: "Unsupported project extension." }, { status: 400 });
  }

  try {
    library ??= loadLibrary(revision).catch(error => {
      library = undefined;
      throw error;
    });
    const zip = createArchive(await library);
    return new Response(new Uint8Array(zip), {
      headers: {
        "Content-Type": "application/zip",
        "Content-Disposition": `attachment; filename="${projectName}.zip"`,
        "Cache-Control": "no-store",
      },
    });
  } catch (error) {
    console.error("Northbound download unavailable", error instanceof Error ? error.name : "Unknown error");
    return Response.json({ error: "The project download is temporarily unavailable." },
      { status: 503, headers: { "Retry-After": "60", "Cache-Control": "no-store" } });
  }
}
