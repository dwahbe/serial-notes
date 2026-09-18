import { getSecret } from "astro:env/server";
import { SITE } from "../consts";

// One home for the site's GitHub API calls (changelog, /admin release stats,
// the Cta star count), so auth, timeouts, and the repo name can't drift apart.

/** "owner/name", parsed from the repo URL in SITE. */
export const GITHUB_REPO = new URL(SITE.github).pathname.replace(/^\/|\/$/g, "");

/**
 * GET `repos/<owner>/<name><path>`. Sends GITHUB_TOKEN when it's set: that
 * lifts the limit from 60 requests/hour per IP — shared with every other
 * tenant on Vercel's egress IPs — to 5,000/hour per token. A rejected token
 * (expired or revoked) retries once without it, so a stale secret degrades to
 * the anonymous limit instead of taking every GitHub-backed page down.
 */
export async function githubApi(
  path: string,
  { timeoutMs = 10_000 }: { timeoutMs?: number } = {},
): Promise<Response> {
  const url = `https://api.github.com/repos/${GITHUB_REPO}${path}`;
  const get = (token?: string) =>
    fetch(url, {
      headers: {
        Accept: "application/vnd.github+json",
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
      signal: AbortSignal.timeout(timeoutMs),
    });

  const token = getSecret("GITHUB_TOKEN");
  const res = await get(token);
  if (token && res.status === 401) {
    console.warn("GITHUB_TOKEN was rejected (401); retrying unauthenticated. Rotate it in Vercel.");
    return get();
  }
  return res;
}

export interface GitHubRelease {
  tag_name: string;
  published_at: string | null;
  html_url: string;
  body: string | null;
  draft: boolean;
  prerelease: boolean;
  assets: Array<{ download_count: number }>;
}

/** The first 100 releases, newest first (GitHub's order). Throws on any failure. */
export async function fetchRawReleases(): Promise<GitHubRelease[]> {
  const res = await githubApi("/releases?per_page=100");
  if (!res.ok) throw new Error(`GitHub API failed (${res.status})`);
  const data: unknown = await res.json();
  if (!Array.isArray(data)) throw new Error("GitHub API returned a non-list");
  return data as GitHubRelease[];
}
