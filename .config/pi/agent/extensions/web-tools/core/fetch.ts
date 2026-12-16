/**
 * Shared web fetch core: fetch a public web page and return its main content
 * as Markdown.
 *
 * Two backends:
 * 1. Direct fetch (local): Markdown, plain text and JSON are returned as-is;
 *    HTML is reduced to its main content with Readability and converted to
 *    Markdown with Turndown.
 * 2. Cloudflare Browser Rendering (`/content` endpoint): used when `render` is
 *    set, when the direct HTML contains too little content, or when direct
 *    fetch is blocked. Configured via `CLOUDFLARE_BROWSER_RUN_ACCOUNT_ID` and
 *    `CLOUDFLARE_BROWSER_RUN_API_TOKEN`.
 *
 * Rejects private, loopback and link-local IP addresses and internal hostnames.
 */

import { lookup } from "node:dns/promises";
import { BlockList, isIP } from "node:net";
import { Readability } from "@mozilla/readability";
import { parseHTML } from "linkedom";
import TurndownService from "turndown";
// @ts-expect-error The package has no type declarations.
import { gfm } from "turndown-plugin-gfm";

const CLOUDFLARE_API_BASE_URL = "https://api.cloudflare.com/client/v4/accounts";
const DIRECT_TIMEOUT_MS = 20_000;
const CLOUDFLARE_TIMEOUT_MS = 120_000;
const MAX_DIRECT_BYTES = 10 * 1024 * 1024;
const MAX_REDIRECTS = 5;
const MAX_RETRIES = 3;
const BASE_DELAY_MS = 2_000;
const MAX_DELAY_MS = 30_000;
/** Minimum time between Cloudflare requests (Workers Free: 1 per 10 seconds). */
const CLOUDFLARE_MIN_INTERVAL_MS = 10_000;
/** Minimum Readability article length before falling back to Cloudflare. */
const MIN_ARTICLE_CHARS = 200;
const MAX_OUTLINE_ENTRIES = 80;
const MAX_OUTLINE_BYTES = 8 * 1024;
const USER_AGENT =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36";
const ACCEPT =
  "text/markdown, text/html;q=0.9, application/xhtml+xml;q=0.9, text/plain;q=0.8, application/json;q=0.8, */*;q=0.5";
const BLOCKED_STATUSES = new Set([401, 403, 429, 503]);

export type FetchSource = "direct" | "cloudflare";

export interface FetchInput {
  url: string;
  render?: boolean;
}

export interface Page {
  source: FetchSource;
  url: string;
  status?: number;
  title?: string;
  markdown: string;
  /** Whether the main content was found (always true for non-HTML). */
  extracted: boolean;
}

export interface FetchResult {
  requestedUrl: string;
  page: Page;
  notes: string[];
  header: string;
  markdown: string;
  outline: string;
}

interface CloudflareResponse {
  success?: boolean;
  result?: string;
  errors?: Array<{ code?: number; message?: string }>;
  meta?: { status?: number; title?: string; finalUrl?: string };
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function redact(text: string, secret: string): string {
  return secret ? text.split(secret).join("[redacted]") : text;
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/**
 * An error that applies to every backend, e.g. a blocked host or an unsupported
 * content type, so no fallback is tried.
 */
export class PolicyError extends Error {}

function sleep(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal.aborted) return reject(signal.reason);
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      reject(signal.reason);
    };
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

function retryDelay(response: Response | undefined, attempt: number): number {
  const retryAfter = response?.headers.get("retry-after");
  if (retryAfter) {
    const seconds = Number(retryAfter);
    if (Number.isFinite(seconds)) return Math.min(seconds * 1000, MAX_DELAY_MS);
    const date = Date.parse(retryAfter);
    if (!Number.isNaN(date)) {
      return Math.min(Math.max(date - Date.now(), 0), MAX_DELAY_MS);
    }
  }
  return Math.min(BASE_DELAY_MS * 2 ** attempt, MAX_DELAY_MS);
}

function isRetryableStatus(status: number): boolean {
  return status === 408 || status === 429 || status >= 500;
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes}B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)}KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)}MB`;
}

// ---------------------------------------------------------------------------
// Private address protection
// ---------------------------------------------------------------------------

const privateAddresses = new BlockList();
for (const [network, prefix] of [
  ["0.0.0.0", 8],
  ["10.0.0.0", 8],
  ["100.64.0.0", 10],
  ["127.0.0.0", 8],
  ["169.254.0.0", 16],
  ["172.16.0.0", 12],
  ["192.0.0.0", 24],
  ["192.168.0.0", 16],
  ["198.18.0.0", 15],
  ["224.0.0.0", 4],
  ["240.0.0.0", 4],
] as const) {
  privateAddresses.addSubnet(network, prefix, "ipv4");
}
for (const [network, prefix] of [
  ["::", 128],
  ["::1", 128],
  ["fc00::", 7],
  ["fe80::", 10],
  ["ff00::", 8],
] as const) {
  privateAddresses.addSubnet(network, prefix, "ipv6");
}

function isPrivateAddress(address: string): boolean {
  const mapped = /^::ffff:(\d+\.\d+\.\d+\.\d+)$/i.exec(address);
  if (mapped) return privateAddresses.check(mapped[1], "ipv4");
  return privateAddresses.check(address, isIP(address) === 6 ? "ipv6" : "ipv4");
}

const INTERNAL_SUFFIXES = [
  ".localhost",
  ".local",
  ".internal",
  ".intranet",
  ".corp",
  ".lan",
  ".home.arpa",
];

/** Reject URLs that point to internal hosts or private network addresses. */
export async function assertPublicUrl(url: URL): Promise<void> {
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new PolicyError(`Unsupported URL protocol: ${url.protocol}`);
  }
  if (url.username || url.password) {
    throw new PolicyError("URLs with credentials are not allowed");
  }

  const hostname = url.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  const blocked = `Refusing to fetch ${url.hostname}: internal hosts and private network addresses are not allowed`;
  if (isIP(hostname)) {
    if (isPrivateAddress(hostname)) throw new PolicyError(blocked);
    return;
  }
  if (
    hostname === "localhost" ||
    !hostname.includes(".") ||
    INTERNAL_SUFFIXES.some((suffix) => hostname.endsWith(suffix))
  ) {
    throw new PolicyError(blocked);
  }

  let addresses: Array<{ address: string }>;
  try {
    addresses = await lookup(hostname, { all: true });
  } catch (error) {
    throw new Error(`Cannot resolve ${hostname}: ${errorMessage(error)}`);
  }
  if (addresses.some(({ address }) => isPrivateAddress(address))) {
    throw new PolicyError(blocked);
  }
}

// ---------------------------------------------------------------------------
// HTML to Markdown
// ---------------------------------------------------------------------------

const SELF_LINK_TEXT =
  /^(#|¶|§|🔗|anchor|permalink|heading self-link|direct link to .*|link to (this )?(heading|section))$/i;

function createTurndown(): TurndownService {
  const turndown = new TurndownService({
    headingStyle: "atx",
    codeBlockStyle: "fenced",
    bulletListMarker: "-",
    emDelimiter: "_",
  });
  turndown.use(gfm);
  turndown.remove(["script", "style", "noscript", "template", "iframe"]);

  turndown.addRule("anchors", {
    filter: (node) => node.nodeName === "A",
    replacement: (content, node) => {
      const element = node as HTMLElement;
      const href = element.getAttribute("href")?.trim() ?? "";
      const label = (
        content.trim() ||
        element.getAttribute("aria-label") ||
        element.getAttribute("title") ||
        ""
      ).trim();
      if (href.startsWith("#") && (!label || SELF_LINK_TEXT.test(label))) {
        return "";
      }
      if (!href || href.startsWith("javascript:")) return content;
      if (!content.trim()) return "";
      const title = element.getAttribute("title");
      const titlePart = title ? ` "${title.replace(/"/g, '\\"')}"` : "";
      return `[${content}](${href.replace(/[()]/g, encodeURIComponent)}${titlePart})`;
    },
  });

  turndown.addRule("images", {
    filter: "img",
    replacement: (_content, node) => {
      const element = node as HTMLElement;
      const src = element.getAttribute("src")?.trim() ?? "";
      const alt = (element.getAttribute("alt") ?? "")
        .replace(/\s+/g, " ")
        .trim();
      if (!src || !alt || src.startsWith("data:")) return "";
      return `![${alt}](${src})`;
    },
  });
  return turndown;
}

const turndown = createTurndown();

function absolutizeUrls(document: Document, pageUrl: string): void {
  let base = pageUrl;
  const baseHref = document.querySelector("base[href]")?.getAttribute("href");
  if (baseHref) {
    try {
      base = new URL(baseHref, pageUrl).toString();
    } catch {
      // Keep the page URL.
    }
  }
  for (const [selector, attribute] of [
    ["a[href]", "href"],
    ["img[src]", "src"],
  ] as const) {
    for (const element of document.querySelectorAll(selector)) {
      const value = element.getAttribute(attribute)?.trim();
      if (
        !value ||
        value.startsWith("#") ||
        /^(data|javascript|mailto):/i.test(value)
      ) {
        continue;
      }
      try {
        element.setAttribute(attribute, new URL(value, base).toString());
      } catch {
        // Leave invalid URLs unchanged.
      }
    }
  }
}

function cleanMarkdown(markdown: string): string {
  return markdown
    .replace(/[ \t]+$/gm, "")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function htmlToMarkdown(
  html: string,
  pageUrl: string,
): { title?: string; markdown: string; extracted: boolean } {
  const { document } = parseHTML(
    /<html[\s>]/i.test(html)
      ? html
      : `<!DOCTYPE html><html><head></head><body>${html}</body></html>`,
  );
  absolutizeUrls(document as unknown as Document, pageUrl);
  const pageTitle = document.title?.trim() || undefined;

  let article: ReturnType<Readability["parse"]> = null;
  try {
    const { document: copy } = parseHTML(document.toString());
    article = new Readability(copy as unknown as Document).parse();
  } catch {
    // Fall back to the whole body.
  }

  const articleText = article?.textContent?.trim() ?? "";
  if (article?.content && articleText.length >= MIN_ARTICLE_CHARS) {
    return {
      title: article.title?.trim() || pageTitle,
      markdown: cleanMarkdown(turndown.turndown(article.content)),
      extracted: true,
    };
  }

  for (const element of document.querySelectorAll(
    "script, style, noscript, template, svg, nav, header, footer, aside, form, iframe, [role=navigation], [aria-hidden=true]",
  )) {
    element.remove();
  }
  const body = document.body;
  return {
    title: pageTitle,
    markdown: body ? cleanMarkdown(turndown.turndown(body.innerHTML)) : "",
    extracted: false,
  };
}

// ---------------------------------------------------------------------------
// Direct fetch
// ---------------------------------------------------------------------------

type DirectResult =
  | { kind: "page"; page: Page }
  | { kind: "blocked"; status: number; url: string };

function contentKind(
  contentType: string,
  body: Uint8Array,
): "html" | "text" | "binary" {
  const type = contentType.split(";")[0].trim().toLowerCase();
  if (/^(image|audio|video|font)\//.test(type)) return "binary";
  if (type === "text/html" || type === "application/xhtml+xml") return "html";
  if (
    type.startsWith("text/") ||
    /[+/](json|xml|yaml|x-yaml|toml|javascript|x-sh)$/.test(type) ||
    type === "application/json"
  ) {
    return "text";
  }
  if (type && type !== "application/octet-stream") return "binary";

  const head = body.subarray(0, 1024);
  if (head.includes(0)) return "binary";
  const start = new TextDecoder().decode(head).trimStart().toLowerCase();
  return start.startsWith("<!doctype html") || start.startsWith("<html")
    ? "html"
    : "text";
}

function isMarkdown(contentType: string, url: URL): boolean {
  const type = contentType.split(";")[0].trim().toLowerCase();
  return (
    type === "text/markdown" ||
    type === "text/x-markdown" ||
    /\.(md|markdown|mdx)$/i.test(url.pathname)
  );
}

function markdownTitle(markdown: string): string | undefined {
  const frontMatter = /^---\r?\n([\s\S]*?)\r?\n---/.exec(markdown)?.[1];
  const fromFrontMatter = frontMatter
    ? /^title:\s*["']?(.+?)["']?\s*$/m.exec(frontMatter)?.[1]
    : undefined;
  if (fromFrontMatter) return fromFrontMatter;

  let fence = false;
  for (const line of markdown.split("\n")) {
    if (/^\s*(```|~~~)/.test(line)) fence = !fence;
    if (fence) continue;
    const heading = /^#\s+(.+?)\s*#*\s*$/.exec(line);
    if (heading) return heading[1];
  }
  return undefined;
}

function decode(body: Uint8Array, contentType: string): string {
  const charset = /charset=["']?([\w-]+)/i.exec(contentType)?.[1];
  try {
    return new TextDecoder(charset || "utf-8").decode(body);
  } catch {
    return new TextDecoder("utf-8").decode(body);
  }
}

async function readBody(response: Response): Promise<Uint8Array> {
  if (!response.body) return new Uint8Array();
  const chunks: Uint8Array[] = [];
  let size = 0;
  const reader = response.body.getReader();
  while (size < MAX_DIRECT_BYTES) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    size += value.byteLength;
  }
  await reader.cancel().catch(() => {});
  return Buffer.concat(chunks).subarray(0, MAX_DIRECT_BYTES);
}

async function fetchDirect(
  url: URL,
  signal: AbortSignal,
): Promise<DirectResult> {
  let current = url;
  for (let redirects = 0; ; redirects++) {
    await assertPublicUrl(current);
    const response = await fetch(current, {
      redirect: "manual",
      signal,
      headers: { "User-Agent": USER_AGENT, Accept: ACCEPT },
    });

    const location = response.headers.get("location");
    if (response.status >= 300 && response.status < 400 && location) {
      await response.body?.cancel();
      if (redirects >= MAX_REDIRECTS) throw new Error("Too many redirects");
      current = new URL(location, current);
      continue;
    }

    if (BLOCKED_STATUSES.has(response.status)) {
      await response.body?.cancel();
      return {
        kind: "blocked",
        status: response.status,
        url: current.toString(),
      };
    }

    const contentType = response.headers.get("content-type") ?? "";
    const body = await readBody(response);
    const kind = contentKind(contentType, body);
    if (kind === "binary") {
      throw new PolicyError(
        `Unsupported content type: ${contentType.split(";")[0] || "unknown"}`,
      );
    }

    const text = decode(body, contentType);
    const finalUrl = current.toString();
    if (kind === "text") {
      const markdown = text.trim();
      return {
        kind: "page",
        page: {
          source: "direct",
          url: finalUrl,
          status: response.status,
          title: isMarkdown(contentType, current)
            ? markdownTitle(markdown)
            : undefined,
          markdown,
          extracted: true,
        },
      };
    }
    const extracted = htmlToMarkdown(text, finalUrl);
    return {
      kind: "page",
      page: {
        source: "direct",
        url: finalUrl,
        status: response.status,
        ...extracted,
      },
    };
  }
}

// ---------------------------------------------------------------------------
// Cloudflare Browser Rendering
// ---------------------------------------------------------------------------

let cloudflareQueue: Promise<void> = Promise.resolve();
let lastCloudflareRequestEnd = 0;

function withCloudflareQueue<T>(task: () => Promise<T>): Promise<T> {
  const run = cloudflareQueue.then(async () => {
    try {
      return await task();
    } finally {
      lastCloudflareRequestEnd = Date.now();
    }
  });
  cloudflareQueue = run.then(
    () => {},
    () => {},
  );
  return run;
}

async function waitForCloudflareSlot(signal: AbortSignal): Promise<void> {
  const wait =
    lastCloudflareRequestEnd + CLOUDFLARE_MIN_INTERVAL_MS - Date.now();
  if (wait > 0) await sleep(wait, signal);
}

function formatCloudflareErrors(data: CloudflareResponse | undefined): string {
  const errors = (data?.errors ?? [])
    .map(
      (error) => `${error.message ?? "unknown error"} (${error.code ?? "?"})`,
    )
    .join("; ");
  return errors || "unknown error";
}

async function fetchCloudflare(
  url: URL,
  accountId: string,
  token: string,
  signal: AbortSignal,
): Promise<Page> {
  const endpoint = `${CLOUDFLARE_API_BASE_URL}/${encodeURIComponent(accountId)}/browser-rendering/content`;
  const body = JSON.stringify({
    url: url.toString(),
    rejectResourceTypes: ["image", "font", "media"],
  });

  const data = await withCloudflareQueue(async () => {
    for (let attempt = 0; ; attempt++) {
      await waitForCloudflareSlot(signal);
      let response: Response;
      try {
        response = await fetch(endpoint, {
          method: "POST",
          signal,
          headers: {
            Authorization: `Bearer ${token}`,
            "Content-Type": "application/json",
          },
          body,
        });
      } catch (error) {
        lastCloudflareRequestEnd = Date.now();
        if (signal.aborted || attempt >= MAX_RETRIES) {
          throw new Error(
            `Cloudflare request failed: ${redact(errorMessage(error), token)}`,
          );
        }
        await sleep(retryDelay(undefined, attempt), signal);
        continue;
      }

      if (isRetryableStatus(response.status) && attempt < MAX_RETRIES) {
        lastCloudflareRequestEnd = Date.now();
        await response.body?.cancel();
        await sleep(retryDelay(response, attempt), signal);
        continue;
      }

      const text = redact(await response.text(), token);
      let parsed: CloudflareResponse | undefined;
      try {
        parsed = JSON.parse(text) as CloudflareResponse;
      } catch {
        // Reported below.
      }
      if (
        !response.ok ||
        !parsed?.success ||
        typeof parsed.result !== "string"
      ) {
        const reason = parsed
          ? formatCloudflareErrors(parsed)
          : text.slice(0, 500);
        throw new Error(`Cloudflare error (${response.status}): ${reason}`);
      }
      return parsed;
    }
  });

  const finalUrl = data.meta?.finalUrl || url.toString();
  const extracted = htmlToMarkdown(data.result ?? "", finalUrl);
  return {
    source: "cloudflare",
    url: finalUrl,
    status: data.meta?.status,
    ...extracted,
    title: extracted.title || data.meta?.title,
  };
}

// ---------------------------------------------------------------------------
// Outline & Public API
// ---------------------------------------------------------------------------

/** Headings of a Markdown document with 1-based line numbers. */
export function buildOutline(markdown: string): string {
  const headings: Array<{ line: number; level: number; text: string }> = [];
  let fence: string | undefined;
  markdown.split("\n").forEach((line, index) => {
    const fenceMatch = /^\s*(```|~~~)/.exec(line);
    if (fenceMatch) {
      if (!fence) fence = fenceMatch[1];
      else if (fence === fenceMatch[1]) fence = undefined;
      return;
    }
    if (fence) return;
    const heading = /^(#{1,6})\s+(.+?)\s*#*\s*$/.exec(line);
    if (heading) {
      headings.push({
        line: index + 1,
        level: heading[1].length,
        text: heading[2],
      });
    }
  });

  let maxLevel = 6;
  let selected = headings;
  while (maxLevel > 1 && selected.length > MAX_OUTLINE_ENTRIES) {
    maxLevel--;
    selected = headings.filter((heading) => heading.level <= maxLevel);
  }
  const minLevel = Math.min(...selected.map((heading) => heading.level));
  const lines: string[] = [];
  let size = 0;
  for (const heading of selected.slice(0, MAX_OUTLINE_ENTRIES)) {
    const entry = `${"  ".repeat(heading.level - minLevel)}- L${heading.line}: ${heading.text}`;
    size += Buffer.byteLength(entry) + 1;
    if (size > MAX_OUTLINE_BYTES) break;
    lines.push(entry);
  }
  if (lines.length < headings.length) {
    lines.push(`(${headings.length - lines.length} more headings not shown)`);
  }
  return lines.join("\n");
}

function finalizeResult(
  requestedUrl: string,
  page: Page,
  notes: string[],
): FetchResult {
  if (!page.extracted) {
    notes.push(
      "The main content could not be identified; the output may include navigation or miss content.",
    );
  }
  const header = [
    `URL: ${page.url}`,
    ...(page.title ? [`Title: ${page.title}`] : []),
    ...(page.status !== undefined && page.status !== 200
      ? [`Status: ${page.status}`]
      : []),
    `Fetched via: ${page.source === "direct" ? "direct request" : "Cloudflare Browser Rendering"}`,
    ...notes.map((note) => `Note: ${note}`),
  ].join("\n");

  const markdown = page.markdown || "(no content)";
  return {
    requestedUrl,
    page,
    notes,
    header,
    markdown,
    outline: buildOutline(markdown),
  };
}

export async function fetchWeb(
  input: FetchInput,
  signal?: AbortSignal,
): Promise<FetchResult> {
  let url: URL;
  try {
    url = new URL(input.url);
  } catch {
    throw new Error(`Invalid URL: ${input.url}`);
  }
  await assertPublicUrl(url);

  const accountId = process.env.CLOUDFLARE_BROWSER_RUN_ACCOUNT_ID;
  const token = process.env.CLOUDFLARE_BROWSER_RUN_API_TOKEN;
  const notes: string[] = [];
  const direct = () =>
    fetchDirect(
      url,
      AbortSignal.any([
        ...(signal ? [signal] : []),
        AbortSignal.timeout(DIRECT_TIMEOUT_MS),
      ]),
    );

  if (!accountId || !token) {
    if (input.render) {
      notes.push("Browser rendering is not configured; fetched directly.");
    }
    const response = await direct();
    if (response.kind === "blocked") {
      throw new Error(
        `Direct request was blocked (HTTP ${response.status}) and browser rendering is not configured.`,
      );
    }
    return finalizeResult(input.url, response.page, notes);
  }

  let fallback: Page | undefined;
  let reason = "Rendered in a browser as requested.";
  if (!input.render) {
    try {
      const response = await direct();
      if (
        response.kind === "page" &&
        (response.page.extracted || (response.page.status ?? 200) >= 400)
      ) {
        return finalizeResult(input.url, response.page, notes);
      }
      if (response.kind === "page") {
        fallback = response.page;
        reason =
          "No main content found in the direct response; rendered in a browser.";
      } else {
        reason = `Direct request was blocked (HTTP ${response.status}); rendered in a browser.`;
      }
    } catch (error) {
      if (signal?.aborted || error instanceof PolicyError) throw error;
      reason = `Direct request failed (${errorMessage(error)}); rendered in a browser.`;
    }
  }

  try {
    const page = await fetchCloudflare(
      url,
      accountId,
      token,
      AbortSignal.any([
        ...(signal ? [signal] : []),
        AbortSignal.timeout(CLOUDFLARE_TIMEOUT_MS),
      ]),
    );
    notes.push(reason);
    return finalizeResult(input.url, page, notes);
  } catch (error) {
    if (signal?.aborted || error instanceof PolicyError) throw error;
    const failure = `Browser rendering failed (${errorMessage(error)})`;

    if (input.render) {
      const response = await direct().catch(() => undefined);
      if (response?.kind !== "page") throw error;
      fallback = response.page;
    }
    if (!fallback) throw new Error(`${reason.split(";")[0]}. ${failure}.`);
    notes.push(
      `${failure}; showing the direct response, which may be incomplete.`,
    );
    return finalizeResult(input.url, fallback, notes);
  }
}
