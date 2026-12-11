# Shared Jira filter helper for CmdBar scripts.
# Expects CALLER_SCRIPT and JIRA_JQL to be set by the calling script.

set -euo pipefail

CMDBAR_LIB_DIR="$(dirname "$(realpath "$CALLER_SCRIPT")")/../lib"
BIN_DIR="${HOME}/.local/bin"
# shellcheck source=./rex-open.sh
source "$CMDBAR_LIB_DIR/rex-open.sh"

if [[ "${1:-}" == "__open" ]]; then
  key="${2:-}"
  [[ -n "$key" ]] || exit 0
  open_in_rex_session "Jira: $key" "$BIN_DIR/fzfjira" "key = $key"
  exit 0
fi

"$BIN_DIR/fzfjira" __json "$JIRA_JQL" | jq -c --arg script "$CALLER_SCRIPT" '
  def color_map($c):
    {
      "31": "red",
      "32": "green",
      "33": "orange",
      "34": "blue",
      "35": "purple",
      "37": "gray"
    }[$c] // "gray";

  map({
    id: ("jira:" + .key),
    title: ("[" + .key + "] " + .summary),
    subtitle: ([.type, .priority, .assignee] | map(select(. != null and . != "")) | join(" · ")),
    icon: "checklist",
    iconColor: color_map(.statusColor),
    badge: .status,
    keywords: (["jira", .key, .type, .assignee, .status, .priority] | map(select(. != null and . != ""))),
    action: {
      type: "run",
      label: "Open in Rex",
      command: [$script, "__open", .key]
    }
  } + (if (.url // "") != "" then {
    secondaryAction: {
      type: "open",
      label: "Open in Browser",
      target: .url
    }
  } else {
    secondaryAction: {
      type: "copy",
      label: "Copy Key",
      text: .key
    }
  } end))
'
