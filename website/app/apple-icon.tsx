import { ImageResponse } from "next/og";
import { Mark } from "./mark";

export const size = { width: 180, height: 180 };
export const contentType = "image/png";

export default function AppleIcon() {
  return new ImageResponse(
    <div style={{ width: "100%", height: "100%", display: "flex", alignItems: "center", justifyContent: "center", background: "#101010" }}>
      <Mark size={135} />
    </div>,
    size,
  );
}
