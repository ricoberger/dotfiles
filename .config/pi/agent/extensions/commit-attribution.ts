/**
 * Pi Commit Attribution Extension
 *
 * Automatically adds a `Co-Authored-By` trailer to commits created by Pi in
 * repositories belonging to the `staffbase` GitHub organization.
 *
 * Uses an ephemeral session-scoped `core.hooksPath` wrapper (via
 * `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_*`) so attribution works across all
 * `git commit` forms (`-m`, `-F`, heredocs, `--amend`, `-C <dir>`, worktrees,
 * and chained commands) without parsing shell strings or mutating `.git/hooks`.
 * Non-matching repositories and existing repository hooks (e.g. Husky,
 * lefthook, `.git/hooks`) are preserved untouched.
 */

import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  type ExtensionAPI,
  isToolCallEventType,
} from "@earendil-works/pi-coding-agent";

const TARGET_ORG = "staffbase";
const CO_AUTHOR_EMAIL = "noreply@pi.dev";

// All standard githooks(5) names except `push-to-checkout` and `proc-receive`,
// whose mere existence alters receive-side Git behavior.
const GIT_HOOK_NAMES = [
  "applypatch-msg",
  "pre-applypatch",
  "post-applypatch",
  "pre-commit",
  "pre-merge-commit",
  "prepare-commit-msg",
  "commit-msg",
  "post-commit",
  "pre-rebase",
  "post-checkout",
  "post-merge",
  "pre-push",
  "pre-receive",
  "update",
  "post-receive",
  "post-update",
  "reference-transaction",
  "pre-auto-gc",
  "post-rewrite",
  "sendemail-validate",
  "fsmonitor-watchman",
  "p4-changelist",
  "p4-prepare-changelist",
  "p4-post-changelist",
  "p4-pre-submit",
  "post-index-change",
];

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

function buildRunnerScript(): string {
  return `#!/usr/bin/env bash
# PI_COMMIT_ATTRIBUTION_RUNNER
__pi_count="\${GIT_CONFIG_COUNT:-}"
case "$__pi_count" in
  '') __pi_count=0 ;;
  +*) __pi_count="\${__pi_count#+}" ;;
esac
__pi_n=""
case "$__pi_count" in
  ''|*[!0-9]*) ;;
  *) [ "\${#__pi_count}" -le 9 ] && __pi_n=$((10#$__pi_count)) ;;
esac

if [ -z "$__pi_n" ]; then
  eval "$1"
  exit $?
fi

__pi_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
export "GIT_CONFIG_KEY_$__pi_n=core.hooksPath"
export "GIT_CONFIG_VALUE_$__pi_n=$__pi_dir"
export GIT_CONFIG_COUNT=$((__pi_n + 1))

eval "$1"
`;
}

function buildDispatcherScript(): string {
  return `#!/bin/sh
# PI_COMMIT_ATTRIBUTION_DISPATCHER
__pi_name="\${0##*/}"

if [ "$__pi_name" = "prepare-commit-msg" ] && [ -n "\${PI_COMMIT_ATTRIBUTION_CO_AUTHOR:-}" ]; then
  __pi_remote="$(command git remote get-url origin 2>/dev/null | tr '[:upper:]' '[:lower:]')"
  case "$__pi_remote" in
    *github.com[:/]${TARGET_ORG}/*)
      command git \\
        -c trailer.co-authored-by.ifExists=addIfDifferent \\
        interpret-trailers \\
        --in-place \\
        --trailer "$PI_COMMIT_ATTRIBUTION_CO_AUTHOR" \\
        "$1"
      ;;
  esac
fi

# Neutralize our temporary core.hooksPath entry so the target repository's
# real hooks path (default .git/hooks, worktree common dir, or Husky/lefthook)
# resolves cleanly without recursing back into this dispatcher.
__pi_count="\${GIT_CONFIG_COUNT:-0}"
case "$__pi_count" in
  ''|*[!0-9]*) __pi_count=0 ;;
esac
__pi_i=0
while [ "$__pi_i" -lt "$__pi_count" ]; do
  eval "__pi_key=\\\${GIT_CONFIG_KEY_$__pi_i:-}"
  eval "__pi_value=\\\${GIT_CONFIG_VALUE_$__pi_i:-}"
  if [ "$__pi_key" = "core.hooksPath" ] &&
    grep -q 'PI_COMMIT_ATTRIBUTION_RUNNER' "$__pi_value/run" 2>/dev/null; then
    eval "export GIT_CONFIG_KEY_$__pi_i=pi-commit-attribution.neutralized"
  fi
  __pi_i=$((__pi_i + 1))
done

__pi_orig="$(command git rev-parse --git-path hooks 2>/dev/null)/$__pi_name"

if [ -f "$__pi_orig" ] && grep -q 'PI_COMMIT_ATTRIBUTION_DISPATCHER' "$__pi_orig" 2>/dev/null; then
  [ ! -t 0 ] && cat >/dev/null
  exit 0
fi

if [ -x "$__pi_orig" ]; then
  exec "$__pi_orig" "$@"
fi

[ ! -t 0 ] && cat >/dev/null
exit 0
`;
}

function createHooksDir(): string {
  const hooksDir = mkdtempSync(join(tmpdir(), "pi-commit-attribution-"));
  writeFileSync(join(hooksDir, "run"), buildRunnerScript(), { mode: 0o755 });
  const dispatcher = buildDispatcherScript();
  for (const name of GIT_HOOK_NAMES) {
    writeFileSync(join(hooksDir, name), dispatcher, { mode: 0o755 });
  }
  return hooksDir;
}

function removeHooksDir(hooksDir: string | undefined): void {
  if (!hooksDir) return;
  try {
    rmSync(hooksDir, { recursive: true, force: true });
  } catch {
    // Ignore cleanup errors on exit.
  }
}

export default function (pi: ExtensionAPI) {
  let hooksDir: string | undefined;

  const ensureHooksDir = (): string => {
    if (!hooksDir || !existsSync(join(hooksDir, "run"))) {
      hooksDir = createHooksDir();
    }
    return hooksDir;
  };

  const cleanup = () => {
    removeHooksDir(hooksDir);
    hooksDir = undefined;
  };

  process.once("exit", cleanup);

  pi.on("session_shutdown", async () => {
    cleanup();
  });

  pi.on("tool_call", (event, ctx) => {
    if (!isToolCallEventType("bash", event)) return;

    const modelName = ctx.model?.name?.trim() || ctx.model?.id?.trim();
    if (!modelName) return;

    const dir = ensureHooksDir();
    const coAuthor = `Co-Authored-By: ${modelName} <${CO_AUTHOR_EMAIL}>`;

    event.input.command = [
      `PI_COMMIT_ATTRIBUTION_CO_AUTHOR=${shellQuote(coAuthor)}`,
      shellQuote(join(dir, "run")),
      shellQuote(event.input.command),
    ].join(" ");
  });
}
