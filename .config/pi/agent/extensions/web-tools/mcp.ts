#!/usr/bin/env node
/**
 * Standalone stdio MCP server exposing `web_search` and `web_fetch` backed by
 * `./core/`, for use with MCP clients such as CmdBar, Claude Desktop, etc.
 *
 * Run with:
 *   node /path/to/web-tools/mcp.ts
 */

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { type FetchResult, fetchWeb, formatBytes } from "./core/fetch.ts";
import { searchWeb } from "./core/search.ts";

const DEFAULT_MAX_LINES = 2_000;
const DEFAULT_MAX_BYTES = 50 * 1024;

function formatFetchForMcp(
  fetched: FetchResult,
  offset?: number,
  limit?: number,
): string {
  const allLines = fetched.markdown.split("\n");
  const totalLines = allLines.length;
  const totalBytes = Buffer.byteLength(fetched.markdown, "utf8");

  const startLine = Math.max(1, Math.floor(offset ?? 1));
  if (startLine > totalLines) {
    return `${fetched.header}\n\n[Offset ${startLine} is past the end of the page (${totalLines} lines).]`;
  }

  const maxLines = Math.max(1, Math.floor(limit ?? DEFAULT_MAX_LINES));
  const includeOutline =
    startLine === 1 &&
    Boolean(fetched.outline) &&
    (totalLines > maxLines || totalBytes > DEFAULT_MAX_BYTES);
  const outlineSection = includeOutline
    ? `Outline (line numbers for offset):\n${fetched.outline}\n\n`
    : "";
  const byteBudget = Math.max(
    DEFAULT_MAX_BYTES -
      Buffer.byteLength(fetched.header + outlineSection, "utf8") -
      512,
    4 * 1024,
  );

  const selected: string[] = [];
  let bytesUsed = 0;
  for (
    let i = startLine - 1;
    i < totalLines && selected.length < maxLines;
    i++
  ) {
    const line = allLines[i];
    const lineBytes = Buffer.byteLength(line, "utf8") + (selected.length > 0 ? 1 : 0);
    if (selected.length > 0 && bytesUsed + lineBytes > byteBudget) break;
    selected.push(line);
    bytesUsed += lineBytes;
  }

  const endLine = startLine + selected.length - 1;
  const truncated = startLine > 1 || endLine < totalLines;
  const content = selected.join("\n");

  if (!truncated) {
    return `${fetched.header}\n\n${content}`;
  }

  const nextHint =
    endLine < totalLines
      ? ` Call web_fetch again with offset=${endLine + 1} (or a line number from the outline) to read more.`
      : "";
  const notice = `[Showing lines ${startLine}-${endLine} of ${totalLines} (${formatBytes(bytesUsed)} of ${formatBytes(totalBytes)}).${nextHint}]`;
  return `${fetched.header}\n\n${outlineSection}${content}\n\n${notice}`;
}

const server = new McpServer({
  name: "web-tools",
  version: "1.0.0",
});

server.registerTool(
  "web_search",
  {
    title: "Web Search",
    description:
      "Search the web with the Brave Search API and return the top results with titles, URLs, dates and extracted page excerpts. Optionally restrict results to domains or a publication date range. Use web_fetch to read a result in full.",
    inputSchema: {
      query: z
        .string()
        .describe(
          "A focused query about a single topic, e.g. 'Kubernetes 1.38 release changes'.",
        ),
      includeDomains: z
        .array(z.string())
        .optional()
        .describe(
          "Restrict results to these domains, including their subdomains, e.g. ['kubernetes.io'].",
        ),
      excludeDomains: z
        .array(z.string())
        .optional()
        .describe("Exclude results from these domains."),
      freshness: z
        .string()
        .optional()
        .describe(
          "Restrict results by recency: oneDay, oneWeek, oneMonth, oneYear, YYYY-MM-DD, or YYYY-MM-DD..YYYY-MM-DD.",
        ),
    },
    annotations: { readOnlyHint: true, openWorldHint: true },
  },
  async (params, extra) => {
    try {
      const output = await searchWeb(params, extra.signal);
      return { content: [{ type: "text", text: output.text }] };
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      return { isError: true, content: [{ type: "text", text: message }] };
    }
  },
);

server.registerTool(
  "web_fetch",
  {
    title: "Web Fetch",
    description:
      "Fetch a public web page and return its main content as Markdown (navigation and page chrome removed). Markdown, plain text and JSON are returned as-is. Large pages include a heading outline; pass offset/limit to read specific sections.",
    inputSchema: {
      url: z.string().describe("Public http(s) URL of the page to fetch."),
      render: z
        .boolean()
        .optional()
        .describe(
          "Render the page in a headless browser (slower and rate-limited). Use only when a direct fetch was empty or incomplete.",
        ),
      offset: z
        .number()
        .int()
        .min(1)
        .optional()
        .describe("1-based line number to start reading from when paging."),
      limit: z
        .number()
        .int()
        .min(1)
        .optional()
        .describe("Maximum number of lines to return."),
    },
    annotations: { readOnlyHint: true, openWorldHint: true },
  },
  async (params, extra) => {
    try {
      const fetched = await fetchWeb(
        { url: params.url, render: params.render },
        extra.signal,
      );
      const text = formatFetchForMcp(fetched, params.offset, params.limit);
      return { content: [{ type: "text", text }] };
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      return { isError: true, content: [{ type: "text", text: message }] };
    }
  },
);

const transport = new StdioServerTransport();
await server.connect(transport);
