import type { OGImageOptions } from "astro-og-canvas";

// The one social-card design, shared by the site-wide /og.png (drawn at build)
// and the per-release changelog cards (drawn on request), so they can't drift.

/**
 * Asset paths are relative to the project root, which is also the working
 * directory of the deployed Vercel function — `astro.config.mjs` bundles these
 * files (and CanvasKit's wasm) into the function via `includeFiles`, because
 * none of them is reachable by Vercel's import tracing.
 */
export const OG_LOGO_PATH = "./src/og-logo.png";
// Static Geist weights, committed (OFL, see og-fonts/OFL.txt) rather than
// fetched: the release cards are drawn at request time, and a download there
// would add a network dependency astro-og-canvas can't time out or retry.
export const OG_FONT_BOLD = "./src/og-fonts/Geist-Bold.ttf";
export const OG_FONT_REGULAR = "./src/og-fonts/Geist-Regular.ttf";

/**
 * The site-wide card. The ?v= busts per-URL link-preview caches (iMessage,
 * Slack, etc.) — bump it whenever the card artwork changes, or clients keep
 * showing the stale image.
 */
export const SITE_CARD_PATH = "/og.png?v=2";

/**
 * Hashed into every release card's URL alongside its text. Bump it whenever
 * the card design (cardBase, fitTitle) changes: chat apps cache previews per
 * URL, so an unchanged URL keeps showing the old artwork.
 */
export const CARD_DESIGN_VERSION = 1;

export const cardBase = {
  bgGradient: [[10, 10, 10]], // --color-ink
  // og-logo.png = the site-header lockup (white mark + "Serial Notes") on
  // transparency, rendered at 3× — regenerate with `bun scripts/make-og-logo.mjs`
  // and keep this width at ⅓ of the PNG's.
  logo: { path: OG_LOGO_PATH, size: [378] },
  padding: 80,
  border: { color: [64, 64, 64], width: 14, side: "block-end" },
  // Regular is only for release cards' description line; they add it.
  fonts: [OG_FONT_BOLD],
  font: {
    title: {
      color: [250, 250, 250],
      size: 68,
      weight: "Bold",
      families: ["Geist"],
      lineHeight: 1.1,
    },
    description: {
      color: [160, 160, 160],
      size: 32,
      weight: "Normal",
      families: ["Geist"],
      lineHeight: 1.3,
    },
  },
  format: "PNG",
} satisfies Omit<OGImageOptions, "title">;

// ── Title fit ─────────────────────────────────────────────────
// astro-og-canvas has no line cap or clipping: a title taller than the space
// between logo and footer pushes the description off the card. So pick the
// largest size whose wrapped height fits, using per-glyph width estimates for
// Geist Bold (calibrated so real headlines wrap as drawn), and truncate with
// an ellipsis only if even the smallest size can't hold it.

// 1200 − 80 inline margins − 80 extra right padding the library reserves.
const TITLE_WIDTH = 1200 - 80 * 2 - 80;
// Room between the logo block and the bottom margin + border (≈312px), less
// the spacer line and one description line.
const TITLE_HEIGHT = 240;
const TITLE_SIZES = [68, 58, 50, 42];

/** Advance width of one character in ems (Geist Bold, estimated). */
function glyphWidth(ch: string): number {
  const cp = ch.codePointAt(0)!;
  if (cp >= 0x1100) return 1.05; // CJK, emoji, and other wide scripts
  if (ch === " ") return 0.25;
  if (/[ijlrtf.,:;'!|()\[\]]/.test(ch)) return 0.3;
  if (/[MW]/.test(ch)) return 0.9;
  if (/[mw]/.test(ch)) return 0.8;
  if (/[A-Z]/.test(ch)) return 0.66;
  if (/[0-9]/.test(ch)) return 0.58;
  return 0.54;
}

const textWidth = (text: string, size: number) =>
  Array.from(text).reduce((w, ch) => w + glyphWidth(ch), 0) * size;

/**
 * A word wider than a whole line is broken between characters, as CanvasKit
 * does — which is also how unspaced scripts (CJK) and long URLs wrap.
 */
function splitOverlong(word: string, size: number): string[] {
  if (textWidth(word, size) <= TITLE_WIDTH) return [word];
  const chunks = [""];
  for (const ch of word) {
    if (textWidth(chunks[chunks.length - 1] + ch, size) > TITLE_WIDTH) chunks.push("");
    chunks[chunks.length - 1] += ch;
  }
  return chunks;
}

/** Greedy word wrap into lines no wider than TITLE_WIDTH. */
function wrap(words: string[], size: number): string[] {
  const lines: string[] = [];
  for (const word of words.flatMap((w) => splitOverlong(w, size))) {
    const last = lines.at(-1);
    if (last !== undefined && textWidth(`${last} ${word}`, size) <= TITLE_WIDTH) {
      lines[lines.length - 1] = `${last} ${word}`;
    } else {
      lines.push(word);
    }
  }
  return lines;
}

const words = (text: string) => text.split(/\s+/).filter(Boolean);
const fits = (text: string, size: number) =>
  wrap(words(text), size).length <= Math.floor(TITLE_HEIGHT / (size * 1.1));

/** Largest title size that fits the card, and the (possibly truncated) text. */
export function fitTitle(title: string): { size: number; text: string } {
  for (const size of TITLE_SIZES) {
    if (fits(title, size)) return { size, text: title };
  }
  // Still too long at the smallest size: drop trailing words (characters, for
  // an unspaced run) until it fits with an ellipsis.
  const size = TITLE_SIZES.at(-1)!;
  let text = title.trim();
  while (text && !fits(`${text} …`, size)) {
    const cut = text.lastIndexOf(" ");
    text = cut > 0 ? text.slice(0, cut).trimEnd() : Array.from(text).slice(0, -1).join("");
  }
  return { size, text: `${text}…` };
}
