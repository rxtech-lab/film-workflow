import { readFile } from "node:fs/promises";
import { ImageResponse } from "next/og";
import { Mark } from "../mark";

// Serve the English card at its original URL without making it the default
// metadata for every language or the global 404.
export const dynamic = "force-static";
const size = { width: 1200, height: 630 };

export async function GET() {
  const still = await readFile("public/videos/coast-share.jpg", "base64");
  return new ImageResponse(
    <div style={{
      display: "flex", flexDirection: "column", justifyContent: "center",
      width: "100%", height: "100%", padding: 78, color: "#faf8f5",
      backgroundImage: `url(data:image/jpeg;base64,${still})`,
    }}>
      <div style={{ display: "flex", gap: 12, alignItems: "center", fontSize: 30 }}>
        <Mark /> FlowcyCut
      </div>
      <div style={{
        display: "flex", flexDirection: "column", margin: "42px 0",
        fontSize: 100, fontWeight: 700, letterSpacing: -5, lineHeight: 1,
      }}>
        <span>Your story.</span>
        <span style={{ fontStyle: "italic" }}>Your cut.</span>
      </div>
      <div style={{ fontSize: 28 }}>AI video editor for Mac</div>
    </div>,
    size,
  );
}
