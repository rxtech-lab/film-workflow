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
