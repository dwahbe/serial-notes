// @ts-check
import { defineConfig, passthroughImageService } from 'astro/config';

import tailwindcss from '@tailwindcss/vite';
import vercel from '@astrojs/vercel';
import { createRequire } from 'node:module';
import { dirname, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

// CanvasKit's wasm, resolved exactly as astro-og-canvas resolves it at runtime
// (require.resolve from its own location), so a dependency bump that nests a
// different canvaskit-wasm can't leave the function with a mismatched copy.
const ogCanvasRequire = createRequire(createRequire(import.meta.url).resolve('astro-og-canvas'));
const canvasKitWasm = `./${relative(
  dirname(fileURLToPath(import.meta.url)),
  ogCanvasRequire.resolve('canvaskit-wasm/bin/full/canvaskit.wasm'),
)}`;

// https://astro.build/config
export default defineConfig({
  // Keep in sync with SITE.url in src/consts.ts — enables absolute URL building
  // (canonical/OG) via Astro.site. The sitemap builds from SITE.url directly.
  site: 'https://serialnotes.app',
  // Static-first: every existing page prerenders exactly as before; only routes
  // that opt out with `export const prerender = false` (/admin, /appcast.xml,
  // /changelog, /changelog/og/[version].png, /oauth/notion/start,
  // /api/notion/token) run as Vercel server functions.
  // The two /oauth/notion/*callback pages stay static — they only bounce the
  // browser into the app's custom URL scheme.
  adapter: vercel({
    // The changelog's per-release preview cards (/changelog/og/[version].png)
    // are drawn in the function with astro-og-canvas. Vercel's import tracing
    // can't see these: CanvasKit locates its wasm with a runtime-built path,
    // and the logo and fonts are read from disk by path (lib/ogCard.ts).
    includeFiles: [
      canvasKitWasm,
      "./src/og-logo.png",
      "./src/og-fonts/Geist-Bold.ttf",
      "./src/og-fonts/Geist-Regular.ttf",
    ],
  }),
  // No page uses astro:assets (logos are plain /public files, the OG image is
  // astro-og-canvas), yet Astro injects a live /_image server function whenever
  // any route is on-demand — backed by sharp + libheif by default. The no-op
  // service drops sharp (~18 MB of native binaries) from the Vercel function
  // and removes that image-decoder attack surface (GHSA-26w7-cxv4-gfx2 class).
  image: { service: passthroughImageService() },
  // Astro 7 changed the default to 'jsx', which also strips whitespace between
  // inline elements; keep the Astro 6 behavior so page text spacing is unchanged.
  compressHTML: true,
  // Dev/preview only (Vercel ignores it): honor an externally assigned port
  // (e.g. Claude's preview harness) so parallel sessions don't fight over 4321.
  server: { port: Number(process.env.PORT ?? 4321) },
  vite: {
    plugins: [tailwindcss()]
  }
});