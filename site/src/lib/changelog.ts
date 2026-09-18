import { SITE } from "../consts";
import { fetchRawReleases } from "./github";

// ── GitHub source ─────────────────────────────────────────────
// The GitHub Releases page stays the single source of truth for release notes
// (house style lives in RELEASING.md); nothing is duplicated into the repo.
// The changelog page renders whatever the releases currently say, so editing a
// release body on GitHub updates the site with no commit and no redeploy —
// which matters because CI publishes a release with generated notes and the
// real write-up lands as an edit afterwards.

export interface Release {
  version: string; // "0.3.2"
  publishedAt: string; // ISO 8601
  url: string; // GitHub release page
  body: string; // raw Markdown
}

export async function fetchReleases(): Promise<Release[]> {
  const raw = await fetchRawReleases();
  return raw
    .filter((r) => !r.draft && r.published_at)
    .map((r) => ({
      version: r.tag_name.replace(/^v/, ""),
      publishedAt: r.published_at!,
      url: r.html_url,
      body: (r.body ?? "").replace(/\r\n/g, "\n"),
    }))
    .sort((a, b) => b.publishedAt.localeCompare(a.publishedAt));
}

// ── Markdown ──────────────────────────────────────────────────
// A deliberately small renderer for exactly the grammar the release notes use
// (RELEASING.md pins the house style): a lead sentence, `##` sections, `-`
// bullets with a bold lead-in, and inline bold / italic / code / links. A
// general Markdown dependency would be far more code for no extra coverage
// here, and hand-rolling keeps every element's classes under this page's
// control instead of fighting a prose reset.
//
// Everything is escaped before any markup is inserted and link hrefs are
// scheme-checked, so a release body can never inject HTML into the page.

export type Block =
  | { kind: "heading"; level: number; text: string }
  | { kind: "paragraph"; text: string }
  | { kind: "list"; items: string[] };

export interface ParsedRelease {
  /**
   * Lead sentence, used as the entry's headline. Null when the body opens with
   * something structural instead (the two oldest releases lead with a `##`
   * section or a full opening paragraph).
   */
  headline: string | null;
  /** Empty when the body has no notes of its own (CI's placeholder). */
  blocks: Block[];
}

// A lead paragraph longer than this isn't a headline, it's an opening
// paragraph — keep it in the body and let the version carry the title.
const HEADLINE_MAX = 180;

// The trailing compare-link line, in both spellings the notes have used
// (`**Full changelog**: <url>`, `**Full Changelog:** <url>`). Dropped: each
// entry already links to its release, which carries it.
const FULL_CHANGELOG = /^\*\*full\s+changelog:?\*\*:?\s*\S+$/i;

// GitHub hides HTML comments; so must we. CI's generated placeholder notes
// open with one ("Release notes generated using configuration in …").
const HTML_COMMENT = /<!--[\s\S]*?-->/g;

export function parseRelease(body: string): ParsedRelease {
  const blocks: Block[] = [];
  let list: string[] | null = null;
  let para: string[] | null = null;

  const flushPara = () => {
    if (para) blocks.push({ kind: "paragraph", text: para.join(" ") });
    para = null;
  };
  const flushList = () => {
    if (list) blocks.push({ kind: "list", items: list });
    list = null;
  };
  const flushAll = () => {
    flushPara();
    flushList();
  };

  for (const raw of body.replace(HTML_COMMENT, "").split("\n")) {
    const line = raw.trim();

    if (!line) {
      flushAll();
      continue;
    }

    if (FULL_CHANGELOG.test(line)) {
      flushAll();
      continue;
    }

    const heading = line.match(/^(#{1,6})\s+(.*)$/);
    if (heading) {
      flushAll();
      blocks.push({
        // Entry headlines are h2, so body headings start one level below.
        kind: "heading",
        level: Math.min(heading[1].length + 1, 6),
        text: heading[2],
      });
      continue;
    }

    const item = line.match(/^[-*+]\s+(.*)$/);
    if (item) {
      flushPara();
      (list ??= []).push(item[1]);
      continue;
    }

    // A plain line while a list is open is that item's wrapped continuation;
    // otherwise it's paragraph text.
    if (list) list[list.length - 1] += ` ${line}`;
    else (para ??= []).push(line);
  }
  flushAll();

  // Only lift a lead paragraph when something remains behind it — a release
  // whose whole body is one sentence keeps that sentence as its body.
  let headline: string | null = null;
  const lead = blocks[0];
  if (
    blocks.length > 1 &&
    lead?.kind === "paragraph" &&
    lead.text.length <= HEADLINE_MAX
  ) {
    headline = lead.text;
    blocks.shift();
  }

  return { headline, blocks };
}

const escapeHtml = (s: string) =>
  s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");

/**
 * Only web-safe schemes survive; anything else renders as plain text. Relative
 * targets resolve against `base` (the release's own page), matching where the
 * same link points on GitHub.
 */
function safeHref(url: string, base: string): string | null {
  try {
    const parsed = new URL(url, base);
    return ["http:", "https:", "mailto:"].includes(parsed.protocol)
      ? parsed.href
      : null;
  } catch {
    return null;
  }
}

const anchor = (href: string, inner: string) =>
  `<a href="${escapeHtml(href)}" target="_blank" rel="noopener noreferrer" class="text-link">${inner}</a>`;

// Bold, then italic, applied to already-escaped text. Delimiters must hug
// non-space text (Markdown's flanking rule), so "2 * 3 and 4 * 5" stays
// literal, and italic can't start or end inside a word or a `**` pair.
const emphasis = (html: string) =>
  html
    .replace(/\*\*(?=\S)(.+?)(?<=\S)\*\*/g, '<strong class="font-medium text-ink">$1</strong>')
    .replace(/(?<![\w*])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?![\w*])/g, "<em>$1</em>");

const CODE_SPAN = /``(.+?)``|`([^`]+?)`/g;
const LINK = /\[([^\]]+)\]\(([^)\s]+)\)/g;
const BARE_URL = /\bhttps?:\/\/[^\s<>"'`]+/g;
// Placeholders for finished HTML (code spans, links). Private-use characters:
// they survive escaping untouched, no emphasis pattern can match them, and
// release text won't contain them.
const SLOT = /(\d+)/g;

/**
 * Inline Markdown → HTML. Anything that must not be re-interpreted is rendered
 * first and parked in a placeholder: code spans (release notes quote raw
 * Markdown inside backticks — `` `__bold__` `` must stay literal), then links,
 * then bare URLs. Only the text left between them is escaped and emphasized,
 * so an asterisk in a URL can never become markup inside an `href`.
 */
export function renderInline(src: string, base = `${SITE.github}/`): string {
  const held: string[] = [];
  const hold = (html: string) => `${held.push(html) - 1}`;

  // Double-backtick spans first: they exist precisely to hold a backtick.
  let text = src.replace(CODE_SPAN, (_m, dbl, single) =>
    hold(
      `<code class="rounded bg-line-soft px-1 py-px font-mono text-[0.9em] text-ink">${escapeHtml(String(dbl ?? single).trim())}</code>`,
    ),
  );

  text = text.replace(LINK, (m, label: string, url: string) => {
    const href = safeHref(url, base);
    return href ? hold(anchor(href, emphasis(escapeHtml(label)))) : m;
  });

  // GitHub autolinks bare URLs (e.g. the PR links in generated notes).
  // Sentence punctuation right after one belongs to the sentence.
  text = text.replace(BARE_URL, (match) => {
    const url = match.replace(/[.,;:!?)\]]+$/, "");
    const href = safeHref(url, base);
    return href ? hold(anchor(href, escapeHtml(url))) + match.slice(url.length) : match;
  });

  const restore = (s: string): string =>
    s.replace(SLOT, (m, i: string) => {
      const html = held[Number(i)];
      return html === undefined ? m : restore(html);
    });
  return restore(emphasis(escapeHtml(text)));
}

/** UTC, so every reader sees the same date the server rendered. */
export const formatDate = (iso: string) =>
  new Date(iso).toLocaleDateString("en-US", {
    year: "numeric",
    month: "long",
    day: "numeric",
    timeZone: "UTC",
  });

/** Stable, URL-safe anchor for deep links: 0.3.2 → "v0-3-2". */
export const anchorFor = (version: string) =>
  `v${version.replace(/[^a-zA-Z0-9]+/g, "-")}`;
