# Shared terminal title (OSC 2) and Rex pane/window label helpers for
# interactive scripts in ~/.local/bin. Source via:
#   source "$(dirname "$SCRIPT")/../lib/rex-title.sh"

# Set the terminal title (OSC 2). Pass an empty string to clear it.
set_title() {
  (exec >/dev/tty) 2>/dev/null || return 0
  printf '\033]2;%s\033\\' "$1" >/dev/tty
}

# Label the current Rex pane (and its tab, if it still has an auto-generated
# "Window <id>" label) when running standalone (not as a "sidebar:*" pane),
# saving the previous labels so rex_restore_labels can restore them on exit.
REX_PREV_BLOCK_LABEL=""
REX_RENAMED_WINDOW=""

rex_set_labels() {
  local label="$1" rex="${REX:-rex}" info block_label win_id win_label
  [[ "${TERM_PROGRAM:-}" == rex && -n "${REX_BLOCK:-}" ]] || return 0
  command -v "$rex" >/dev/null 2>&1 || return 0
  info="$("$rex" block inspect "$REX_BLOCK" --json 2>/dev/null)" || return 0
  block_label="$(jq -r '.block.label // empty' <<<"$info")"
  [[ "$block_label" == sidebar:* ]] && return 0
  win_id="$(jq -r '.block.window_id // empty' <<<"$info")"

  if [[ -n "$block_label" && "$block_label" != "$label" ]]; then
    REX_PREV_BLOCK_LABEL="$block_label"
    "$rex" api call -s "$REX_BLOCK" session.set_block_label \
      "$(jq -nc --arg b "$REX_BLOCK" --arg l "$label" '{block_id: $b, label: $l}')" >/dev/null 2>&1 || true
  fi

  if [[ -z "${REX_FLOAT:-}" && -n "$win_id" ]]; then
    win_label="$("$rex" window ls -s "$REX_BLOCK" --json 2>/dev/null |
      jq -r --arg w "$win_id" '.windows[]? | select(.window_id == $w) | .label // empty')"
    if [[ "$win_label" =~ ^Window\ [0-9a-f]+$ ]]; then
      REX_RENAMED_WINDOW="$win_id"
      "$rex" api call -s "$REX_BLOCK" session.set_window_label \
        "$(jq -nc --arg w "$win_id" --arg l "$label" '{window_id: $w, label: $l}')" >/dev/null 2>&1 || true
    fi
  fi
}

rex_restore_labels() {
  local rex="${REX:-rex}"
  [[ "${TERM_PROGRAM:-}" == rex && -n "${REX_BLOCK:-}" ]] || return 0
  command -v "$rex" >/dev/null 2>&1 || return 0
  if [[ -n "$REX_PREV_BLOCK_LABEL" ]]; then
    "$rex" api call -s "$REX_BLOCK" session.set_block_label \
      "$(jq -nc --arg b "$REX_BLOCK" --arg l "$REX_PREV_BLOCK_LABEL" '{block_id: $b, label: $l}')" >/dev/null 2>&1 || true
    REX_PREV_BLOCK_LABEL=""
  fi
  if [[ -n "$REX_RENAMED_WINDOW" ]]; then
    "$rex" api call -s "$REX_BLOCK" session.set_window_label \
      "$(jq -nc --arg w "$REX_RENAMED_WINDOW" '{window_id: $w, label: ""}')" >/dev/null 2>&1 || true
    REX_RENAMED_WINDOW=""
  fi
}
