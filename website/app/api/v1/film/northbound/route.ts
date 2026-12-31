import { createArchive, loadLibrary, projectName } from "@/lib/film/northbound";

// All 18 compositions use live MotionSwift ThreeCanvas scenes.
const revision = "c3cc7d703f1f170042d317127750f41e0501bcf2cefc3c7ebf85479b72ba0d1d";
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
