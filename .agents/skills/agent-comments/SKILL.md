---
name: agent-comments
description:
  Reads and acts on project-local comments stored in .nvim-agent-comments.json
  (created from Neovim via core/agent_comments.lua). Use when a repository
  contains .nvim-agent-comments.json or the user asks to address, review, or
  answer their Neovim agent comments.
---

# Agent Comments

Project-local comments created in Neovim are stored in
`.nvim-agent-comments.json` at the Git repository / worktree root (or the
current working directory when outside a Git repository). Each comment attaches
an instruction or question to a line or line range without modifying source
files.

## Start here

Read `.nvim-agent-comments.json` from the repository / worktree root (or the
current working directory when outside Git).

- If the file does not exist, tell the user there are no saved agent comments in
  this project.
- If the file contains malformed JSON, an unsupported `version` (only `1` is
  supported), or invalid records, report the exact problem and leave the file
  untouched.

The top-level object has `version` (`1`) and `comments` (an array of comment
objects). Each comment contains:

- `id`: unique identifier (e.g. `c_1744000000_1a2b`)
- `path`: POSIX path relative to the repository root
- `start_line`, `end_line`: 1-indexed inclusive range where the comment was
  created
- `context`: array of source lines captured around the range
- `context_start_offset`: 0-indexed offset of `start_line` within `context`
- `body`: the comment text
- `status` (optional): `"open"` | `"answered"` | `"resolved"` (defaults to
  `"open"` if absent, or `"answered"` if the latest reply is from an agent)
- `created_at` (optional): ISO-8601 UTC timestamp
- `replies` (optional): array of `{ author?, body, created_at? }`

## Resolve anchors

Source edits may have moved lines since a comment was created. Resolve every
comment's anchor before acting:

```text
for each comment:
  read comment.path from the repository root
  find every exact line-for-line occurrence of comment.context
  if there is exactly one match at 1-indexed line match_start:
    resolved_start = match_start + comment.context_start_offset
    resolved_end = resolved_start + (comment.end_line - comment.start_line)
  else:
    mark the comment stale
```

Compare complete lines including whitespace. Never guess a location when a file
is missing or `context` has zero or multiple matches; report the comment `id`,
`path`, original range, `body`, and stale status so the user can re-anchor it
(`:AgentCommentReanchor`).

## Act on comments

Each comment follows the `open` -> `answered` -> `resolved` lifecycle:

- **`open`**: new comment, or reopened by a user edit / follow-up reply
  (`author: "user"`). Actionable.
- **`answered`**: an agent has already replied and is waiting for the user to
  review it. Skip unless the user explicitly asks to revisit it.
- **`resolved`**: marked done by the user. Skip.

Consider both `body` and any entries in `replies` for context.

For each actionable (`open`) resolved comment:

1. Read the resolved line range and surrounding code.
2. If it requests a change, implement the change. Ask a focused question only
   when ambiguity materially affects correctness or scope.
3. If it asks a question, quote the relevant source and explain it in context.
4. Run relevant checks/tests after making code changes.
5. Append a reply object to the comment's `replies` array and set `status` to
   `"answered"`:

   ```json
   {
     "author": "agent",
     "body": "Concise summary of the change or answer."
   }
   ```

   - Preserve every other field in `.nvim-agent-comments.json`.
   - Create `replies` as an array if absent.
   - `created_at` is optional; do not run a command solely to obtain a
     timestamp.
   - Do not append a reply or change `status` if the requested work failed or is
     incomplete.
   - Never set `status` to `"resolved"` automatically — only the user marks a
     comment resolved (`:AgentCommentResolve`).
   - Do not delete, edit, or re-anchor comments unless the user explicitly asks.

6. Report each handled comment's `id`, resolved `path:range`, and outcome (plus
   any stale comments).

## Store commands (`jq`)

Use `jq` to filter actionable comments and update `.nvim-agent-comments.json`
safely without hand-editing JSON:

```sh
# List actionable ("open") comments
jq '.comments[] | select((.status // (if (.replies // [] | length > 0) and (.replies[-1].author != "user") then "answered" else "open" end)) == "open")' .nvim-agent-comments.json
```

```sh
# Append an agent reply and set status to "answered" (atomic write)
jq --arg id "$COMMENT_ID" --arg body "$REPLY_BODY" '
  .comments |= map(
    if .id == $id then
      .replies = ((.replies // []) + [{author: "agent", body: $body}]) |
      .status = "answered"
    else . end
  )
' .nvim-agent-comments.json > .nvim-agent-comments.json.tmp \
  && mv .nvim-agent-comments.json.tmp .nvim-agent-comments.json
```

For multi-line replies, pass `REPLY_BODY` from a quoted heredoc
(`REPLY_BODY=$(cat <<'EOF' ... EOF)`) so quotes, backticks, and newlines are
escaped safely by `jq`.
