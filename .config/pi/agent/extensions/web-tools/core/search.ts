/**
 * Shared web search core powered by the Brave Search LLM Context API
 * (`POST https://api.search.brave.com/res/v1/llm/context`).
 *
 * Authentication uses `BRAVE_SEARCH_API_KEY` (or `BRAVE_API_KEY` as fallback).
 */

const API_URL = "https://api.search.brave.com/res/v1/llm/context";
const REQUEST_TIMEOUT_MS = 30_000;
const MAX_RETRIES = 3;
const BASE_DELAY_MS = 1_000;
const MAX_DELAY_MS = 30_000;

/** Candidate results considered by Brave; deduplicated and capped afterwards. */
const REQUEST_COUNT = 20;
/** Results returned to the caller. */
const RESULT_COUNT = 10;
/** Token budget for pre-extracted context across all results. */
const MAX_TOKENS = 8_192;
/** Brave LLM Context `q` limit is 600 chars / 75 words. */
const MAX_QUERY_LENGTH = 600;

/** Query parameters for tracking or language selection that create duplicate URLs. */
const TRACKING_PARAMS =
  /^(utm_.*|mtm_.*|from_.*|ref|source|lang|hl|trk|_hsenc|_hsmi|fbclid|gclid|hsa_.*|mc_[a-z]+)$/i;

/** Paginated listing pages, e.g. /blog/page/6/, which only link to articles. */
const LISTING_PATH = /\/page\/\d+\/?$/i;

/** Language path segments of translated pages, e.g. /zh-cn/ or /latest/ja/. */
const LOCALE_SEGMENT =
  /^(ar|bn|cs|da|de|el|es|fa|fi|fr|he|hi|hu|id|it|ja|ko|nl|no|pl|pt|pt-br|ro|ru|sv|th|tr|uk|vi|zh|zh-cn|zh-hans|zh-hant|zh-tw)$/i;

/** Hosting domains whose subdomains are separate sites. */
const SHARED_SUFFIXES = [
  "github.io",
  "gitlab.io",
  "netlify.app",
  "pages.dev",
  "vercel.app",
];

export interface SearchInput {
  query: string;
  includeDomains?: string[];
  excludeDomains?: string[];
  freshness?: string;
}

export interface SearchSource {
  title: string;
  url: string;
}

export interface SearchOutput {
  query: string;
  includeDomains?: string[];
  excludeDomains?: string[];
  freshness?: string;
  text: string;
  sources: SearchSource[];
}

interface BraveGenericResult {
  url?: string | null;
  title?: string | null;
  snippets?: string[] | null;
}

interface BraveSourceMeta {
  title?: string | null;
  hostname?: string | null;
  age?: string[] | null;
  snippet?: string | null;
}

interface BraveLlmContextResponse {
  grounding?: {
    generic?: BraveGenericResult[] | null;
  } | null;
  sources?: Record<string, BraveSourceMeta> | null;
  error?: {
    code?: string;
    detail?: string;
    status?: number;
  } | null;
  message?: string | null;
}

interface NormalizedResult {
  url: string;
  title: string;
  date?: string;
  content: string;
}

function redact(text: string, secret: string): string {
  return secret ? text.split(secret).join("[redacted]") : text;
}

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
  const backoff = Math.min(BASE_DELAY_MS * 2 ** attempt, MAX_DELAY_MS);
  return backoff / 2 + Math.random() * (backoff / 2);
}

function isRetryableStatus(status: number): boolean {
  return status === 408 || status === 429 || status >= 500;
}

function getApiKey(): string {
  const key =
    process.env.BRAVE_SEARCH_API_KEY?.trim() ||
    process.env.BRAVE_API_KEY?.trim();
  if (key) return key;
  throw new Error(
    "BRAVE_SEARCH_API_KEY is not set. Create a key at https://api-dashboard.search.brave.com/app/keys, export BRAVE_SEARCH_API_KEY and restart.",
  );
}

export function cleanDomains(domains: string[] | undefined): string[] {
  return [
    ...new Set(
      (domains ?? [])
        .map((domain) =>
          domain
            .trim()
            .toLowerCase()
            .replace(/^https?:\/\//, "")
            .replace(/\/.*$/, ""),
        )
        .filter(Boolean),
    ),
  ];
}

/** Map freshness values to Brave's `freshness` format (`pd`, `pw`, `pm`, `py`, or `YYYY-MM-DDtoYYYY-MM-DD`). */
export function mapFreshness(raw: string | undefined): string | undefined {
  const value = raw?.trim();
  if (!value) return undefined;
  const lower = value.toLowerCase();
  if (lower === "oneday" || lower === "day" || lower === "pd") return "pd";
  if (lower === "oneweek" || lower === "week" || lower === "pw") return "pw";
  if (lower === "onemonth" || lower === "month" || lower === "pm") return "pm";
  if (lower === "oneyear" || lower === "year" || lower === "py") return "py";
  if (/^\d{4}-\d{2}-\d{2}$/.test(value)) return `${value}to${value}`;
  const range = /^(\d{4}-\d{2}-\d{2})(?:\.\.|to)(\d{4}-\d{2}-\d{2})$/.exec(
    value,
  );
  if (range) return `${range[1]}to${range[2]}`;
  throw new Error(
    `Invalid freshness value "${value}". Use oneDay, oneWeek, oneMonth, oneYear, YYYY-MM-DD, or YYYY-MM-DD..YYYY-MM-DD.`,
  );
}

function buildQuery(
  rawQuery: string,
  includeDomains: string[],
  excludeDomains: string[],
): string {
  const parts = [rawQuery.trim()];
  if (includeDomains.length === 1) {
    parts.push(`site:${includeDomains[0]}`);
  } else if (includeDomains.length > 1) {
    parts.push(`(${includeDomains.map((d) => `site:${d}`).join(" OR ")})`);
  }
  for (const domain of excludeDomains) {
    parts.push(`-site:${domain}`);
  }
  const combined = parts.filter(Boolean).join(" ");
  return combined.length > MAX_QUERY_LENGTH
    ? combined.slice(0, MAX_QUERY_LENGTH).trim()
    : combined;
}

function siteOf(hostname: string): string {
  const labels = hostname.split(".");
  const suffix = labels.slice(-2).join(".");
  const sld = labels.at(-2) ?? "";
  const keep =
    labels.length > 2 &&
    (SHARED_SUFFIXES.includes(suffix) ||
      ((labels.at(-1) ?? "").length === 2 &&
        /^(ac|co|com|edu|gov|net|org)$/.test(sld)))
      ? 3
      : 2;
  return labels.slice(-keep).join(".");
}

function matchesDomain(hostname: string, domain: string): boolean {
  return hostname === domain || hostname.endsWith(`.${domain}`);
}

function normalizeUrl(raw: string):
  | {
      url: string;
      hostname: string;
      key: string;
      localized: boolean;
      listing: boolean;
    }
  | undefined {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return undefined;
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") return undefined;

  for (const name of [...url.searchParams.keys()]) {
    if (TRACKING_PARAMS.test(name)) url.searchParams.delete(name);
  }
  url.hash = "";
  if (url.port === "443" || url.port === "80") url.port = "";

  const segments = url.pathname.split("/").filter(Boolean);
  const localized = segments.slice(0, 2).some((s) => LOCALE_SEGMENT.test(s));
  const path = url.pathname
    .split("/")
    .filter((s) => !/^en(-[a-z]{2})?$/i.test(s))
    .join("/")
    .replace(/\/+$/, "")
    .toLowerCase();
  const hostname = url.hostname.toLowerCase().replace(/^www\./, "");
  const key = `${siteOf(hostname)}${path}${url.search}`;
  return {
    url: url.toString(),
    hostname,
    key,
    localized,
    listing: LISTING_PATH.test(url.pathname),
  };
}

function parseResponse(text: string): BraveLlmContextResponse {
  try {
    return JSON.parse(text) as BraveLlmContextResponse;
  } catch {
    throw new Error(
      `Unexpected response from Brave Search: ${text.slice(0, 500) || "(empty)"}`,
    );
  }
}

async function callBraveSearch(
  key: string,
  payload: Record<string, unknown>,
  signal: AbortSignal,
): Promise<NormalizedResult[]> {
  const body = JSON.stringify(payload);

  for (let attempt = 0; ; attempt++) {
    let response: Response | undefined;
    try {
      response = await fetch(API_URL, {
        method: "POST",
        signal,
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          "X-Subscription-Token": key,
        },
        body,
      });
    } catch (error) {
      if (signal.aborted || attempt >= MAX_RETRIES) {
        const message = error instanceof Error ? error.message : String(error);
        throw new Error(`Brave Search request failed: ${redact(message, key)}`);
      }
      await sleep(retryDelay(undefined, attempt), signal);
      continue;
    }

    if (isRetryableStatus(response.status) && attempt < MAX_RETRIES) {
      await response.body?.cancel();
      await sleep(retryDelay(response, attempt), signal);
      continue;
    }

    const text = redact(await response.text(), key);
    if (!response.ok) {
      let detail = text.slice(0, 1000);
      try {
        const parsed = JSON.parse(text) as BraveLlmContextResponse;
        detail =
          [parsed.error?.code, parsed.error?.detail || parsed.message]
            .filter(Boolean)
            .join(": ") || detail;
      } catch {
        // Keep raw body.
      }
      const hint =
        response.status === 402
          ? " Monthly usage limit or prepaid credits exhausted."
          : response.status === 429
            ? " Rate limit exceeded."
            : "";
      throw new Error(
        `Brave Search error (${response.status}): ${detail}${hint}`,
      );
    }

    const parsed = parseResponse(text);
    const items = parsed.grounding?.generic ?? [];
    const sources = parsed.sources ?? {};

    return items
      .filter((item): item is BraveGenericResult & { url: string } =>
        Boolean(item?.url),
      )
      .map((item) => {
        const meta = sources[item.url];
        const dateCandidate = meta?.age?.[1] ?? meta?.age?.[3]?.slice(0, 10);
        const date =
          dateCandidate && /^\d{4}-\d{2}-\d{2}$/.test(dateCandidate)
            ? dateCandidate
            : undefined;
        const snippets = (item.snippets ?? [])
          .map((s) => s.trim())
          .filter(Boolean);
        const content = (
          snippets.length > 0 ? snippets.join("\n\n") : (meta?.snippet ?? "")
        )
          .replace(/\n{3,}/g, "\n\n")
          .trim();
        return {
          url: item.url,
          title: item.title?.trim() || meta?.title?.trim() || item.url,
          date,
          content,
        };
      });
  }
}

function formatResults(
  query: string,
  results: NormalizedResult[],
  includeDomains: string[],
  excludeDomains: string[],
): { text: string; sources: SearchSource[] } {
  const dropLocalized = /^[\x00-\x7F]*$/.test(query);
  const seen = new Set<string>();
  const sources: SearchSource[] = [];
  const entries: string[] = [];

  for (const result of results) {
    if (sources.length >= RESULT_COUNT) break;
    const normalized = normalizeUrl(result.url);
    if (!normalized || normalized.listing || seen.has(normalized.key)) continue;
    if (dropLocalized && normalized.localized) continue;
    if (
      includeDomains.length > 0 &&
      !includeDomains.some((d) => matchesDomain(normalized.hostname, d))
    ) {
      continue;
    }
    if (excludeDomains.some((d) => matchesDomain(normalized.hostname, d))) {
      continue;
    }
    seen.add(normalized.key);

    const title = result.title.trim() || normalized.url;
    sources.push({ title, url: normalized.url });
    const lines = [`[${sources.length}] ${title}`, `URL: ${normalized.url}`];
    if (result.date) lines.push(`Date: ${result.date}`);
    if (result.content) lines.push("", result.content);
    entries.push(lines.join("\n"));
  }

  if (entries.length === 0) {
    return {
      text: "No results found. Rephrase the query, or broaden or remove the domain and freshness filters.",
      sources,
    };
  }
  return { text: entries.join("\n\n---\n\n"), sources };
}

export async function searchWeb(
  input: SearchInput,
  signal?: AbortSignal,
): Promise<SearchOutput> {
  const key = getApiKey();
  const includeDomains = cleanDomains(input.includeDomains);
  const excludeDomains = cleanDomains(input.excludeDomains).filter(
    (domain) => !includeDomains.includes(domain),
  );
  const rawFreshness = input.freshness?.trim() || undefined;
  const braveFreshness = mapFreshness(rawFreshness);
  const braveQuery = buildQuery(input.query, includeDomains, excludeDomains);

  const payload: Record<string, unknown> = {
    q: braveQuery,
    count: REQUEST_COUNT,
    maximum_number_of_urls: REQUEST_COUNT,
    maximum_number_of_tokens: MAX_TOKENS,
    operators: true,
    operators_fallback: includeDomains.length === 0,
  };
  if (braveFreshness) payload.freshness = braveFreshness;

  const requestSignal = AbortSignal.any([
    ...(signal ? [signal] : []),
    AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  ]);
  const results = await callBraveSearch(key, payload, requestSignal);
  const { text, sources } = formatResults(
    input.query,
    results,
    includeDomains,
    excludeDomains,
  );

  return {
    query: input.query,
    ...(includeDomains.length > 0 && { includeDomains }),
    ...(excludeDomains.length > 0 && { excludeDomains }),
    ...(rawFreshness && { freshness: rawFreshness }),
    text,
    sources,
  };
}
