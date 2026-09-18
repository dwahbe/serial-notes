import type { APIRoute } from "astro";
import { generateOpenGraphImage } from "astro-og-canvas";
import { cardBase } from "../lib/ogCard";

// Build-time only: astro-og-canvas renders this to a static /og.png during
// `astro build` (canvaskit-wasm). Nothing ships to the client. The design,
// including the committed Geist font files, lives in lib/ogCard.ts, shared
// with the changelog's per-release cards.
export const prerender = true;

export const GET: APIRoute = async () => {
  const body = await generateOpenGraphImage({
    ...cardBase,
    // No description: just the brand lockup + the headline, kept large and
    // readable at iMessage/Slack preview sizes.
    title: "Meeting notes, where you already work",
  });

  return new Response(body, {
    headers: {
      "Content-Type": "image/png",
      "Cache-Control": "public, max-age=31536000, immutable",
    },
  });
};
