# Shared Rex helpers for CmdBar scripts.

find_rex() {
  local rex_bin="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  if [[ -x "$rex_bin" ]]; then
    printf '%s\n' "$rex_bin"
  elif command -v rex >/dev/null 2>&1; then
    command -v rex
  else
    echo "rex CLI not found" >&2
    return 1
  fi
}

# Print the JSON object of the local Rex macOS app client, polling briefly so
# "open -a Rex" has time to connect.
rex_local_client() {
  local rex_bin="$1" attempts="${2:-10}" json=""
  for ((i = 0; i < attempts; i++)); do
    json="$("$rex_bin" client ls --json 2>/dev/null \
      | jq -c '[.clients[]? | select(.info.kind == "app" and .principal.transport == "unix")][0] // empty')"
    if [[ -n "$json" ]]; then
      printf '%s\n' "$json"
      return 0
    fi
    ((attempts > 1)) && sleep 0.3
  done
  return 1
}

# Switch the local Rex app client to SESSION_ID, opening a window only if Rex
# currently has none.
rex_select_local_session() {
  local rex_bin="$1" client_id="$2" sid="$3"
  [[ -n "$client_id" && -n "$sid" ]] || return 0
  if ! "$rex_bin" -C "$client_id" do session.select session_id="$sid" >/dev/null 2>&1; then
    "$rex_bin" -C "$client_id" do client.window.new >/dev/null 2>&1 || true
    sleep 0.3
    "$rex_bin" -C "$client_id" do session.select session_id="$sid" >/dev/null 2>&1 || true
  fi
}

# Switch the local Rex app client to SESSION_ID on the local server (when HOST
# is empty) or on remote HOST, opening a window only if Rex currently has none.
rex_select_session() {
  local sid="$1" host="${2:-}"
  local rex_bin client_json local_client label target_client srv_args=()
  [[ -n "$sid" ]] || return 0
  rex_bin="$(find_rex)" || return 1

  open -a Rex
  client_json="$(rex_local_client "$rex_bin" 10)" || true
  local_client="$(printf '%s' "$client_json" | jq -r '.client_id // empty')"
  [[ -n "$local_client" ]] || return 0

  if [[ -z "$host" ]]; then
    rex_select_local_session "$rex_bin" "$local_client" "$sid"
    return 0
  fi

  label="$(printf '%s' "$client_json" | jq -r '.info.label // empty')"
  [[ -n "$label" ]] || return 0

  srv_args=(-S "$host")
  target_client="$("$rex_bin" "${srv_args[@]}" client ls --json 2>/dev/null \
    | jq -r --arg label "$label" '.clients[]? | select(.info.kind == "app" and .info.label == $label) | .client_id // empty' \
    | head -n 1)"
  [[ "$target_client" == client:* ]] || return 0

  if ! "$rex_bin" "${srv_args[@]}" -C "$target_client" do session.select session_id="$sid" >/dev/null 2>&1; then
    "$rex_bin" -C "$local_client" do client.window.new >/dev/null 2>&1 || true
    sleep 0.3
    "$rex_bin" "${srv_args[@]}" -C "$target_client" do session.select session_id="$sid" >/dev/null 2>&1 || true
  fi
}

# Open a command in a new temporary Rex session and switch the local Rex app
# window to it (opening a new window only when Rex has none), matching
# apps/Neovim/Neovim.applescript.
open_in_rex_session() {
  local label="$1"
  shift
  local rex_bin out sid client_id
  rex_bin="$(find_rex)" || return 1

  open -a Rex
  out="$("$rex_bin" new "$label" -c "$HOME" --interactive --json -- "$@")"
  sid="$(printf '%s' "$out" | jq -r '.session_id // empty')"
  [[ -n "$sid" ]] || return 1

  client_id="$(rex_local_client "$rex_bin" 10 | jq -r '.client_id // empty')" || true
  rex_select_local_session "$rex_bin" "$client_id" "$sid"
}

# Focus an existing agent's Rex session/window/pane (local or remote host).
focus_rex_agent() {
  local session="$1" block="$2" window="$3" host="${4:-}"
  local rex_bin srv_args=() client_json="" client="" label="" cli_args=()
  rex_bin="$(find_rex)" || return 1

  open -a Rex
  client_json="$(rex_local_client "$rex_bin" 1)" || true
  if [[ -n "$host" ]]; then
    srv_args=(-S "$host")
    label="$(printf '%s' "$client_json" | jq -r '.info.label // empty')"
    if [[ -n "$label" ]]; then
      client="$("$rex_bin" -S "$host" client ls --json 2>/dev/null \
        | jq -r --arg label "$label" '.clients[]? | select(.info.label == $label) | .client_id // empty' \
        | head -n 1)"
    fi
  else
    client="$(printf '%s' "$client_json" | jq -r '.client_id // empty')"
  fi

  [[ "$client" == client:* ]] && cli_args=(-C "$client")
  "$rex_bin" "${srv_args[@]}" "${cli_args[@]}" do session.select session_id="$session" window_id="$window" >/dev/null 2>&1 || true
  "$rex_bin" "${srv_args[@]}" focus -s "$session" "$block" >/dev/null 2>&1 || true
}
