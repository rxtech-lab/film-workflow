import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  async redirects() {
    return [
      { source: "/", destination: "/en", permanent: true },
      { source: "/jp/:path*", destination: "/ja/:path*", permanent: true },
      ...["marketplace", "login", "dashboard", "admin"].map(route => ({
        source: `/${route}/:path*`, destination: `/en/${route}/:path*`, permanent: true,
      })),
    ];
  },
  async headers() {
    // An agent-designed page runs in a sandboxed srcdoc frame, which inherits this
    // policy. `frame-src 'none'` keeps it from navigating itself to another site.
    return [{
      source: "/live/:path*",
      headers: [
        { key: "Content-Security-Policy", value: "frame-src 'none'; frame-ancestors 'none'; base-uri 'none'; object-src 'none'; form-action 'self'" },
        { key: "Referrer-Policy", value: "no-referrer" },
        { key: "X-Content-Type-Options", value: "nosniff" },
        { key: "X-Robots-Tag", value: "noindex, nofollow" },
      ],
    }];
  },
  serverExternalPackages: ["@bradleyhodges/sfsymbols"],
  outputFileTracingIncludes: {
    // The SVG route loads individual symbol modules by name at runtime.
    "/api/sf-symbols": [
      "./node_modules/@bradleyhodges/sfsymbols/package.json",
      "./node_modules/@bradleyhodges/sfsymbols/dist/main/*.js",
    ],
  },
};

export default nextConfig;
