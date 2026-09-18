import type { APIRoute } from "astro";
import { generateOpenGraphImage } from "astro-og-canvas";
import {
  fetchRelease,
  parseRelease,
  releaseCardPath,
  releaseCardText,
  type Release,
} from "../../../lib/changelog";
import {
  cardBase,
  fitTitle,
  OG_FONT_BOLD,
  OG_FONT_REGULAR,
  SITE_CARD_PATH,
} from "../../../lib/ogCard";

// The link-preview card for one release: the site card's design with the
// release's headline and version. /changelog points og:image here for its
// newest release, so a shared link shows what just shipped.
//
// Drawn on request, not at build: a release never triggers a site build, so a
// build-time card would be missing exactly when a new release gets shared.
// Only the canonical URL (version + hash of text and design, see
// releaseCardPath) is ever drawn; each is drawn about once per CDN region and
// then served from cache.
export const prerender = false;

// Version-shaped input only; anything else never reaches GitHub or CanvasKit.
const VERSION = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/;

// Stable answers (unknown version, no notes, non-canonical URL) are cached
// briefly, so a loop of made-up URLs can't spend the GitHub quota /changelog
// and /admin share; transient failures aren't cached at all.
const SHORT_CACHE = "public, s-maxage=300";

// Release lookups are memoized per warm instance for a minute, for the same
// reason: repeated misses cost at most one GitHub call per version per minute.
const LOOKUP_TTL_MS = 60_000;
const lookups = new Map<string, { at: number; release: Promise<Release | null> }>();

function lookup(version: string): Promise<Release | null> {
  const hit = lookups.get(version);
  if (hit && Date.now() - hit.at < LOOKUP_TTL_MS) return hit.release;
  if (lookups.size > 100) lookups.clear(); // bound memory against made-up versions
  const release = fetchRelease(version);
  lookups.set(version, { at: Date.now(), release });
  // A failed lookup is retried on the next request, not remembered.
  release.catch(() => {
    if (lookups.get(version)?.release === release) lookups.delete(version);
  });
  return release;
}

const redirect = (location: string, cacheControl: string, fallback?: string) =>
  new Response(null, {
    status: 302,
    headers: {
      Location: location,
      "Cache-Control": cacheControl,
      // Makes a fallback visible from outside (`curl -I`), not just in logs.
      ...(fallback ? { "X-Card-Fallback": fallback } : {}),
    },
  });

// Any failure falls back to the site-wide card: a preview should never show a
// broken image.
const siteCard = (reason: string, cacheControl: string) =>
  redirect(SITE_CARD_PATH, cacheControl, reason);

export const GET: APIRoute = async ({ params, url }) => {
  const version = params.version ?? "";
  if (!VERSION.test(version)) return new Response("Not found", { status: 404 });

  let release: Release | null;
  try {
    release = await lookup(version);
  } catch (e) {
    console.error("changelog card: release lookup failed:", e);
    return siteCard("github-error", "no-store");
  }
  if (!release) return siteCard("unknown-release", SHORT_CACHE);
  const parsed = parseRelease(release.body);
  // Releases without notes of their own (CI's placeholder) get the site card,
  // like the page does.
  if (!parsed.blocks.length) return siteCard("no-notes", SHORT_CACHE);

  const card = releaseCardText(release, parsed);
  const canonical = releaseCardPath(release.version, card);
  if (url.pathname + url.search !== canonical) return redirect(canonical, SHORT_CACHE);

  try {
    const title = fitTitle(card.title);
    const png = await generateOpenGraphImage({
      ...cardBase,
      fonts: [OG_FONT_BOLD, OG_FONT_REGULAR],
      // The function's filesystem is read-only; the CDN is the cache here.
      cacheDir: false,
      title: title.text,
      description: card.description,
      font: {
        ...cardBase.font,
        title: { ...cardBase.font.title, size: title.size },
      },
    });

    return new Response(png, {
      headers: {
        "Content-Type": "image/png",
        "Cache-Control": "public, max-age=86400, s-maxage=31536000",
      },
    });
  } catch (e) {
    console.error("changelog card: render failed:", e);
    return siteCard("render-error", "no-store");
  }
};
