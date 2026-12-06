-- Local agent comments for Neovim, stored in ".nvim-agent-comments.json" at the
-- Git repository / worktree root (or the current working directory outside Git).
-- Comments are surfaced in-editor as diagnostics and authored/viewed in vertical
-- markdown splits (in the style of "core/prlsp.lua"), so coding agents can read
-- them, act on them, and append replies without modifying source files with
-- inline TODOs.

local M = {}

local STORE_NAME = ".nvim-agent-comments.json"
local STORE_VERSION = 1
local CONTEXT_LINES = 2
local DIAGNOSTIC_SOURCE = "agent-comment"
local NS = vim.api.nvim_create_namespace("agent-comments")

--- @class AgentCommentReply
--- @field author? string
--- @field body string
--- @field created_at? string

--- @alias AgentCommentStatus "open"|"answered"|"resolved"

--- @class AgentComment
--- @field id string
--- @field path string
--- @field start_line integer
--- @field end_line integer
--- @field context string[]
--- @field context_start_offset integer
--- @field body string
--- @field status? AgentCommentStatus
--- @field created_at? string
--- @field replies? AgentCommentReply[]

--- @class AgentCommentStore
--- @field version integer
--- @field comments AgentComment[]

--- @class AgentCommentResolved
--- @field comment AgentComment
--- @field status "anchored"|"stale"
--- @field start_line integer
--- @field end_line integer

--------------------------------------------------------------------------------
-- ROOT & PATH HELPERS
--------------------------------------------------------------------------------

--- Find the project root for the given buffer (or cwd): prefers the Git
--- repository / worktree root, then an existing store file in an ancestor
--- directory, and finally falls back to the current working directory.
--- @param bufnr? integer
--- @return string?
local function find_root(bufnr)
  local path = ""
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    path = vim.api.nvim_buf_get_name(bufnr)
  end
  local cwd = vim.uv.cwd() or ""
  if path == "" then
    path = cwd
  end
  if path == "" then
    return nil
  end
  local root = vim.fs.root(path, ".git") or vim.fs.root(path, STORE_NAME)
  if root then
    return vim.fs.normalize(root)
  end
  return cwd ~= "" and vim.fs.normalize(cwd) or nil
end

--- Return the path of `bufnr` relative to `root` (POSIX-style), or nil if the
--- buffer has no file on disk or lies outside `root`.
--- @param bufnr integer
--- @param root string
--- @return string?
local function relative_path(bufnr, root)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  local abs = vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if abs:sub(1, #prefix) ~= prefix then
    return nil
  end
  return abs:sub(#prefix + 1)
end

--- @param root string
--- @return string
local function store_path(root)
  return root .. "/" .. STORE_NAME
end

--------------------------------------------------------------------------------
-- STORE I/O
--------------------------------------------------------------------------------

--- Read the comment store for `root`. Returns an empty store if the file does
--- not exist, or nil + error message on malformed JSON / unsupported version.
--- @param root string
--- @return AgentCommentStore?
--- @return string?
local function read_store(root)
  local path = store_path(root)
  local fd = io.open(path, "r")
  if not fd then
    return { version = STORE_VERSION, comments = {} }, nil
  end
  local raw = fd:read("*a")
  fd:close()

  if vim.trim(raw) == "" then
    return { version = STORE_VERSION, comments = {} }, nil
  end

  local ok, data = pcall(vim.json.decode, raw)
  if not ok or type(data) ~= "table" then
    return nil, "Malformed JSON in " .. path
  end
  if data.version ~= STORE_VERSION then
    return nil,
      string.format(
        "Unsupported store version (%s) in %s",
        tostring(data.version),
        path
      )
  end
  if type(data.comments) ~= "table" then
    return nil, "Invalid 'comments' field in " .. path
  end

  return data, nil
end

--- Write `store` atomically to `root`. Removes the store file when empty.
--- @param root string
--- @param store AgentCommentStore
--- @return boolean
--- @return string?
local function write_store(root, store)
  local path = store_path(root)
  if #store.comments == 0 then
    if vim.uv.fs_stat(path) then
      local ok, err = os.remove(path)
      if not ok then
        return false, err
      end
    end
    return true, nil
  end

  local ok, encoded = pcall(vim.json.encode, store)
  if not ok then
    return false, tostring(encoded)
  end

  local tmp = string.format("%s.tmp.%d", path, vim.fn.getpid())
  local fd, open_err = io.open(tmp, "w")
  if not fd then
    return false, open_err
  end
  fd:write(encoded .. "\n")
  fd:close()

  local renamed, rename_err = os.rename(tmp, path)
  if not renamed then
    os.remove(tmp)
    return false, rename_err
  end
  return true, nil
end

--- Generate a short unique comment ID.
--- @return string
local function generate_id()
  return string.format("c_%d_%04x", os.time(), math.random(0, 0xffff))
end

--- @return string
local function iso_timestamp()
  return tostring(os.date("!%Y-%m-%dT%H:%M:%SZ"))
end

--------------------------------------------------------------------------------
-- ANCHORING
--------------------------------------------------------------------------------

--- Build context lines and offset around a 1-indexed inclusive line range.
--- @param lines string[]
--- @param start_line integer
--- @param end_line integer
--- @return string[] context
--- @return integer context_start_offset
local function build_context(lines, start_line, end_line)
  local ctx_start = math.max(1, start_line - CONTEXT_LINES)
  local ctx_end = math.min(#lines, end_line + CONTEXT_LINES)

  --- @type string[]
  local context = {}
  for i = ctx_start, ctx_end do
    context[#context + 1] = lines[i]
  end
  return context, start_line - ctx_start
end

--- Resolve `comment` against `lines`. When `comment.context` matches uniquely,
--- returns the resolved 1-indexed range with status `"anchored"`. Otherwise
--- returns `"stale"` with the stored range clamped to `lines`.
--- @param comment AgentComment
--- @param lines string[]
--- @return AgentCommentResolved
local function resolve_comment(comment, lines)
  local context = comment.context or {}
  local ctx_len = #context
  local line_count = #lines

  --- @type integer[]
  local matches = {}
  if ctx_len > 0 and ctx_len <= line_count then
    for i = 1, line_count - ctx_len + 1 do
      local matched = true
      for j = 1, ctx_len do
        if lines[i + j - 1] ~= context[j] then
          matched = false
          break
        end
      end
      if matched then
        matches[#matches + 1] = i
        if #matches > 1 then
          break
        end
      end
    end
  end

  if #matches == 1 then
    local resolved_start = matches[1] + (comment.context_start_offset or 0)
    local resolved_end = resolved_start
      + (comment.end_line - comment.start_line)
    if resolved_start >= 1 and resolved_end <= line_count then
      return {
        comment = comment,
        status = "anchored",
        start_line = resolved_start,
        end_line = resolved_end,
      }
    end
  end

  local max_line = math.max(1, line_count)
  local clamped_start = math.min(math.max(1, comment.start_line), max_line)
  local clamped_end =
    math.min(math.max(clamped_start, comment.end_line), max_line)

  return {
    comment = comment,
    status = "stale",
    start_line = clamped_start,
    end_line = clamped_end,
  }
end

--------------------------------------------------------------------------------
-- DIAGNOSTICS
--------------------------------------------------------------------------------

--- Return the effective workflow status of `comment` ("open", "answered", or
--- "resolved"), inferring a default for legacy entries without a `status` field.
--- @param comment AgentComment
--- @return AgentCommentStatus
local function effective_status(comment)
  if
    comment.status == "open"
    or comment.status == "answered"
    or comment.status == "resolved"
  then
    return comment.status
  end
  local replies = comment.replies or {}
  if #replies > 0 and replies[#replies].author ~= "user" then
    return "answered"
  end
  return "open"
end

--- Build a concise single-line diagnostic summary for `resolved`.
--- @param resolved AgentCommentResolved
--- @return string
local function format_diagnostic_message(resolved)
  local comment = resolved.comment
  local first_line = vim.split(comment.body or "", "\n", { plain = true })[1]
    or ""
  local replies = comment.replies or {}
  local status = effective_status(comment)

  --- @type string[]
  local tags = {}
  if resolved.status == "stale" then
    tags[#tags + 1] = "stale"
  end
  if status == "resolved" then
    tags[#tags + 1] = "resolved"
  elseif status == "answered" then
    tags[#tags + 1] = "answered"
  end
  if #replies == 1 then
    tags[#tags + 1] = "1 reply"
  elseif #replies > 1 then
    tags[#tags + 1] = string.format("%d replies", #replies)
  end

  if #tags > 0 then
    return string.format("[%s] %s", table.concat(tags, ", "), first_line)
  end
  return first_line
end

--- Refresh diagnostics for a single loaded buffer.
--- @param bufnr integer
--- @param store? AgentCommentStore
--- @param root? string
--- @return nil
local function refresh_buffer(bufnr, store, root)
  if
    not vim.api.nvim_buf_is_valid(bufnr)
    or not vim.api.nvim_buf_is_loaded(bufnr)
    or vim.bo[bufnr].buftype ~= ""
  then
    return
  end

  root = root or find_root(bufnr)
  if not root then
    vim.diagnostic.reset(NS, bufnr)
    return
  end

  local rel = relative_path(bufnr, root)
  if not rel then
    vim.diagnostic.reset(NS, bufnr)
    return
  end

  if not store then
    local loaded, err = read_store(root)
    if err or not loaded then
      vim.diagnostic.reset(NS, bufnr)
      return
    end
    store = loaded
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  --- @type vim.Diagnostic[]
  local diagnostics = {}

  for _, comment in ipairs(store.comments) do
    if comment.path == rel then
      local status = effective_status(comment)
      local resolved = resolve_comment(comment, lines)

      local severity = vim.diagnostic.severity.ERROR
      if status == "answered" or status == "resolved" then
        severity = vim.diagnostic.severity.INFO
      elseif resolved.status == "stale" then
        severity = vim.diagnostic.severity.WARN
      end

      diagnostics[#diagnostics + 1] = {
        lnum = resolved.start_line - 1,
        end_lnum = resolved.end_line - 1,
        col = 0,
        end_col = #(lines[resolved.end_line] or ""),
        severity = severity,
        source = DIAGNOSTIC_SOURCE,
        message = format_diagnostic_message(resolved),
        user_data = {
          agent_comment = resolved,
        },
      }
    end
  end

  vim.diagnostic.set(NS, bufnr, diagnostics)
end

--- Refresh diagnostics across all loaded buffers (optionally scoped to `root`).
--- @param target_root? string
--- @return nil
function M.refresh(target_root)
  --- @type table<string, AgentCommentStore|false>
  local cache = {}

  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_buf_is_loaded(bufnr)
      and vim.bo[bufnr].buftype == ""
    then
      local root = find_root(bufnr)
      if root and (not target_root or root == target_root) then
        if cache[root] == nil then
          local store, err = read_store(root)
          if err then
            vim.notify("AgentComments: " .. err, vim.log.levels.ERROR)
            cache[root] = false
          else
            cache[root] = store
          end
        end
        if cache[root] then
          refresh_buffer(bufnr, cache[root], root)
        else
          vim.diagnostic.reset(NS, bufnr)
        end
      end
    end
  end
end

--- Get all agent-comment diagnostics covering the cursor line.
--- @return vim.Diagnostic[]
local function get_diagnostics_at_cursor()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1

  --- @type vim.Diagnostic[]
  local result = {}
  for _, diagnostic in ipairs(vim.diagnostic.get(0, { namespace = NS })) do
    local end_lnum = diagnostic.end_lnum or diagnostic.lnum
    if lnum >= diagnostic.lnum and lnum <= end_lnum then
      result[#result + 1] = diagnostic
    end
  end
  return result
end

--- Resolve a single agent comment covering the cursor line and pass it to
--- `callback`. Prompts via `vim.ui.select` when several comments overlap.
--- @param callback fun(resolved: AgentCommentResolved)
--- @return nil
local function with_comment_at_cursor(callback)
  local diagnostics = get_diagnostics_at_cursor()

  if #diagnostics == 0 then
    vim.notify(
      "AgentComments: No comment found on this line",
      vim.log.levels.WARN
    )
    return
  end

  if #diagnostics == 1 then
    local resolved = vim.tbl_get(diagnostics[1], "user_data", "agent_comment")
    if resolved then
      callback(resolved)
    end
    return
  end

  vim.ui.select(diagnostics, {
    prompt = "Select agent comment:",
    --- @param diagnostic vim.Diagnostic
    format_item = function(diagnostic)
      local resolved = vim.tbl_get(diagnostic, "user_data", "agent_comment")
      local range_label = ""
      if resolved then
        if resolved.start_line == resolved.end_line then
          range_label = string.format("L%d: ", resolved.start_line)
        else
          range_label =
            string.format("L%d-%d: ", resolved.start_line, resolved.end_line)
        end
      end
      return range_label .. (diagnostic.message or "")
    end,
  }, function(choice)
    if choice then
      local resolved = vim.tbl_get(choice, "user_data", "agent_comment")
      if resolved then
        callback(resolved)
      end
    end
  end)
end

--------------------------------------------------------------------------------
-- SPLIT EDITOR & VIEWER (prlsp.lua style)
--------------------------------------------------------------------------------

--- Return a window in the current tabpage displaying `bufnr`, or nil.
--- @param bufnr integer
--- @return integer?
local function win_showing(bufnr)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      return win
    end
  end
  return nil
end

--- Find an existing buffer whose full name matches `name`, or nil.
--- @param name string
--- @return integer?
local function find_named_buffer(name)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_buf_get_name(bufnr) == name
    then
      return bufnr
    end
  end
  return nil
end

--- Focus an existing buffer, opening it in a vertical split if not displayed.
--- @param bufnr integer
--- @return integer
local function focus_buffer(bufnr)
  local win = win_showing(bufnr)
  if win then
    vim.api.nvim_set_current_win(win)
  else
    vim.cmd.vsplit()
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, bufnr)
  end
  return win
end

--- Open a markdown editor in a vertical split. Writing the buffer (":w")
--- submits the text via `callback`; discarding it (":q" or closing) cancels.
--- @param title string
--- @param callback fun(text: string)
--- @param initial_lines? string[]
--- @return integer bufnr
--- @return integer win
local function show_split_editor(title, callback, initial_lines)
  local name = "agent-comments://" .. title

  local existing = find_named_buffer(name)
  if existing then
    return existing, focus_buffer(existing)
  end

  local bufnr = vim.api.nvim_create_buf(false, true)

  vim.api.nvim_buf_set_name(bufnr, name)
  vim.bo[bufnr].buftype = "acwrite"
  vim.bo[bufnr].filetype = "markdown"
  vim.bo[bufnr].bufhidden = "wipe"

  if initial_lines and not vim.tbl_isempty(initial_lines) then
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, initial_lines)
    vim.bo[bufnr].modified = false
  end

  vim.cmd.vsplit()

  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, bufnr)

  local submitted = false

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = bufnr,
    callback = function()
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local text = vim.trim(table.concat(lines, "\n"))
      if text == "" then
        vim.notify(
          "AgentComments: Nothing to submit (buffer is empty)",
          vim.log.levels.WARN
        )
        return
      end

      submitted = true
      vim.bo[bufnr].modified = false

      vim.schedule(function()
        callback(text)
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, true)
        end
      end)
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = bufnr,
    once = true,
    callback = function()
      if not submitted then
        vim.notify("AgentComments: Comment discarded", vim.log.levels.INFO)
      end
    end,
  })

  return bufnr, win
end

--- Open a read-only markdown buffer in a vertical split. Re-opening the same
--- title refreshes the existing buffer instead of creating a duplicate.
--- @param title string
--- @param content string[]
--- @return integer bufnr
--- @return integer win
local function show_split_viewer(title, content)
  local name = "agent-comments://" .. title

  local existing = find_named_buffer(name)
  if existing then
    local win = focus_buffer(existing)
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.bo[existing].modifiable = true
    vim.api.nvim_buf_set_lines(existing, 0, -1, false, content)
    vim.bo[existing].modifiable = false
    return existing, win
  end

  local bufnr = vim.api.nvim_create_buf(false, true)

  vim.api.nvim_buf_set_name(bufnr, name)
  vim.bo[bufnr].filetype = "markdown"
  vim.bo[bufnr].bufhidden = "wipe"

  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, content)
  vim.bo[bufnr].modifiable = false

  vim.cmd.vsplit()

  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, bufnr)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true

  return bufnr, win
end

--------------------------------------------------------------------------------
-- RANGE HELPER
--------------------------------------------------------------------------------

--- Resolve a 1-indexed line range from an explicit `range`, the active visual
--- selection, or the cursor line.
--- @param range? [integer, integer]
--- @return integer? start_line
--- @return integer? end_line
local function resolve_line_range(range)
  local start_line
  local end_line

  if not range then
    local mode = vim.api.nvim_get_mode().mode
    if mode:match("^[vV\22]") then
      start_line = vim.fn.line("v")
      end_line = vim.fn.line(".")
      if start_line > end_line then
        start_line, end_line = end_line, start_line
      end
    else
      local pos = vim.api.nvim_win_get_cursor(0)
      start_line = pos[1]
      end_line = pos[1]
    end
  else
    if not range[1] or not range[2] then
      vim.notify(
        "AgentComments: Invalid range (missing start or end line)",
        vim.log.levels.ERROR
      )
      return nil, nil
    end
    start_line = range[1]
    end_line = range[2]
  end

  if start_line <= 0 or end_line <= 0 or start_line > end_line then
    vim.notify(
      string.format(
        "AgentComments: Invalid line range (%d-%d)",
        start_line,
        end_line
      ),
      vim.log.levels.ERROR
    )
    return nil, nil
  end

  return start_line, end_line
end

--- Format a range label like "path:10" or "path:10-15".
--- @param path string
--- @param start_line integer
--- @param end_line integer
--- @return string
local function format_location(path, start_line, end_line)
  if start_line == end_line then
    return string.format("%s:%d", path, start_line)
  end
  return string.format("%s:%d-%d", path, start_line, end_line)
end

--------------------------------------------------------------------------------
-- ACTIONS
--------------------------------------------------------------------------------

--- Open a markdown split to add an agent comment on the cursor line or range.
--- @param range? [integer, integer]
--- @return nil
function M.add_comment(range)
  local bufnr = vim.api.nvim_get_current_buf()
  local root = find_root(bufnr)
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  local rel = relative_path(bufnr, root)
  if not rel then
    vim.notify(
      "AgentComments: Current buffer is not a file inside the project root",
      vim.log.levels.WARN
    )
    return
  end

  local start_line, end_line = resolve_line_range(range)
  if not start_line or not end_line then
    return
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local context, context_start_offset =
    build_context(lines, start_line, end_line)

  local title = start_line == end_line and (rel .. "#" .. start_line)
    or (rel .. "#" .. start_line .. "-" .. end_line)

  show_split_editor(title, function(body)
    local store, read_err = read_store(root)
    if read_err or not store then
      vim.notify("AgentComments: " .. tostring(read_err), vim.log.levels.ERROR)
      return
    end

    store.comments[#store.comments + 1] = {
      id = generate_id(),
      path = rel,
      start_line = start_line,
      end_line = end_line,
      context = context,
      context_start_offset = context_start_offset,
      body = body,
      status = "open",
      created_at = iso_timestamp(),
      replies = {},
    }

    local ok, write_err = write_store(root, store)
    if not ok then
      vim.notify("AgentComments: " .. tostring(write_err), vim.log.levels.ERROR)
      return
    end

    M.refresh(root)
    vim.notify(
      "AgentComments: Added comment at "
        .. format_location(rel, start_line, end_line),
      vim.log.levels.INFO
    )
  end)
end

--- Show the full comment and its replies at the cursor line in a markdown
--- vertical split.
--- @return nil
function M.show_comment()
  with_comment_at_cursor(function(resolved)
    local comment = resolved.comment
    local location =
      format_location(comment.path, resolved.start_line, resolved.end_line)

    --- @type string[]
    local lines = {}
    --- @type string[]
    local status_parts = { effective_status(comment) }
    if resolved.status == "stale" then
      status_parts[#status_parts + 1] = "stale"
    end
    table.insert(
      lines,
      string.format("# %s (%s)", location, table.concat(status_parts, ", "))
    )
    table.insert(lines, "")

    local header = "## Comment"
    if comment.created_at and comment.created_at ~= "" then
      header = header .. " (" .. comment.created_at .. ")"
    end
    table.insert(lines, header)
    table.insert(lines, "")

    for _, l in ipairs(vim.split(comment.body or "", "\n", { plain = true })) do
      table.insert(lines, l)
    end
    table.insert(lines, "")

    local replies = comment.replies or {}
    for _, reply in ipairs(replies) do
      table.insert(lines, "---")
      table.insert(lines, "")
      local author = reply.author and reply.author ~= "" and reply.author
        or "agent"
      local reply_header = "## @" .. author
      if reply.created_at and reply.created_at ~= "" then
        reply_header = reply_header .. " (" .. reply.created_at .. ")"
      end
      table.insert(lines, reply_header)
      table.insert(lines, "")
      for _, l in ipairs(vim.split(reply.body or "", "\n", { plain = true })) do
        table.insert(lines, l)
      end
      table.insert(lines, "")
    end

    show_split_viewer(location .. "#" .. comment.id, lines)
  end)
end

--- Edit the body of the agent comment at the cursor line in a markdown split.
--- @return nil
function M.edit_comment()
  local bufnr = vim.api.nvim_get_current_buf()
  local root = find_root(bufnr)
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  with_comment_at_cursor(function(resolved)
    local comment = resolved.comment
    local initial = vim.split(comment.body or "", "\n", { plain = true })

    show_split_editor(comment.path .. "#edit-" .. comment.id, function(body)
      local store, read_err = read_store(root)
      if read_err or not store then
        vim.notify(
          "AgentComments: " .. tostring(read_err),
          vim.log.levels.ERROR
        )
        return
      end

      local found = false
      for _, item in ipairs(store.comments) do
        if item.id == comment.id then
          item.body = body
          item.status = "open"
          found = true
          break
        end
      end

      if not found then
        vim.notify(
          "AgentComments: Comment no longer exists in store",
          vim.log.levels.WARN
        )
        return
      end

      local ok, write_err = write_store(root, store)
      if not ok then
        vim.notify(
          "AgentComments: " .. tostring(write_err),
          vim.log.levels.ERROR
        )
        return
      end

      M.refresh(root)
      vim.notify("AgentComments: Updated comment", vim.log.levels.INFO)
    end, initial)
  end)
end

--- Append a follow-up reply to the agent comment at the cursor line.
--- @return nil
function M.reply_comment()
  local bufnr = vim.api.nvim_get_current_buf()
  local root = find_root(bufnr)
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  with_comment_at_cursor(function(resolved)
    local comment = resolved.comment

    show_split_editor(comment.path .. "#reply-" .. comment.id, function(body)
      local store, read_err = read_store(root)
      if read_err or not store then
        vim.notify(
          "AgentComments: " .. tostring(read_err),
          vim.log.levels.ERROR
        )
        return
      end

      local found = false
      for _, item in ipairs(store.comments) do
        if item.id == comment.id then
          item.replies = item.replies or {}
          item.replies[#item.replies + 1] = {
            author = "user",
            body = body,
            created_at = iso_timestamp(),
          }
          item.status = "open"
          found = true
          break
        end
      end

      if not found then
        vim.notify(
          "AgentComments: Comment no longer exists in store",
          vim.log.levels.WARN
        )
        return
      end

      local ok, write_err = write_store(root, store)
      if not ok then
        vim.notify(
          "AgentComments: " .. tostring(write_err),
          vim.log.levels.ERROR
        )
        return
      end

      M.refresh(root)
      vim.notify("AgentComments: Added reply", vim.log.levels.INFO)
    end)
  end)
end

--- Mark the agent comment at the cursor line as resolved.
--- @return nil
function M.resolve_comment()
  local bufnr = vim.api.nvim_get_current_buf()
  local root = find_root(bufnr)
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  with_comment_at_cursor(function(resolved)
    local target_id = resolved.comment.id
    local store, read_err = read_store(root)
    if read_err or not store then
      vim.notify("AgentComments: " .. tostring(read_err), vim.log.levels.ERROR)
      return
    end

    local found = false
    for _, item in ipairs(store.comments) do
      if item.id == target_id then
        item.status = "resolved"
        found = true
        break
      end
    end

    if not found then
      vim.notify(
        "AgentComments: Comment no longer exists in store",
        vim.log.levels.WARN
      )
      return
    end

    local ok, write_err = write_store(root, store)
    if not ok then
      vim.notify("AgentComments: " .. tostring(write_err), vim.log.levels.ERROR)
      return
    end

    M.refresh(root)
    vim.notify("AgentComments: Resolved comment", vim.log.levels.INFO)
  end)
end

--- Delete the agent comment at the cursor line.
--- @return nil
function M.delete_comment()
  local bufnr = vim.api.nvim_get_current_buf()
  local root = find_root(bufnr)
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  with_comment_at_cursor(function(resolved)
    local target_id = resolved.comment.id
    local store, read_err = read_store(root)
    if read_err or not store then
      vim.notify("AgentComments: " .. tostring(read_err), vim.log.levels.ERROR)
      return
    end

    --- @type AgentComment[]
    local remaining = {}
    local removed = false
    for _, item in ipairs(store.comments) do
      if item.id == target_id then
        removed = true
      else
        remaining[#remaining + 1] = item
      end
    end

    if not removed then
      vim.notify(
        "AgentComments: Comment no longer exists in store",
        vim.log.levels.WARN
      )
      return
    end

    store.comments = remaining
    local ok, write_err = write_store(root, store)
    if not ok then
      vim.notify("AgentComments: " .. tostring(write_err), vim.log.levels.ERROR)
      return
    end

    M.refresh(root)
    vim.notify("AgentComments: Deleted comment", vim.log.levels.INFO)
  end)
end

--- Re-anchor a stale comment in the current file to the cursor line or range.
--- @param range? [integer, integer]
--- @return nil
function M.reanchor_comment(range)
  local bufnr = vim.api.nvim_get_current_buf()
  local root = find_root(bufnr)
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  local rel = relative_path(bufnr, root)
  if not rel then
    vim.notify(
      "AgentComments: Current buffer is not a file inside the project root",
      vim.log.levels.WARN
    )
    return
  end

  local start_line, end_line = resolve_line_range(range)
  if not start_line or not end_line then
    return
  end

  local store, read_err = read_store(root)
  if read_err or not store then
    vim.notify("AgentComments: " .. tostring(read_err), vim.log.levels.ERROR)
    return
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  --- @type AgentComment[]
  local stale = {}
  for _, comment in ipairs(store.comments) do
    if comment.path == rel then
      local resolved = resolve_comment(comment, lines)
      if resolved.status == "stale" then
        stale[#stale + 1] = comment
      end
    end
  end

  if #stale == 0 then
    vim.notify(
      "AgentComments: No stale comments in this file",
      vim.log.levels.INFO
    )
    return
  end

  --- @param chosen AgentComment
  local function apply(chosen)
    local context, offset = build_context(lines, start_line, end_line)
    for _, item in ipairs(store.comments) do
      if item.id == chosen.id then
        item.start_line = start_line
        item.end_line = end_line
        item.context = context
        item.context_start_offset = offset
        break
      end
    end

    local ok, write_err = write_store(root, store)
    if not ok then
      vim.notify("AgentComments: " .. tostring(write_err), vim.log.levels.ERROR)
      return
    end

    M.refresh(root)
    vim.notify(
      "AgentComments: Re-anchored comment to "
        .. format_location(rel, start_line, end_line),
      vim.log.levels.INFO
    )
  end

  if #stale == 1 then
    apply(stale[1])
    return
  end

  vim.ui.select(stale, {
    prompt = "Select stale comment to re-anchor:",
    --- @param comment AgentComment
    format_item = function(comment)
      local first_line = vim.split(comment.body or "", "\n", { plain = true })[1]
        or ""
      return string.format(
        "%s: %s",
        format_location(comment.path, comment.start_line, comment.end_line),
        first_line
      )
    end,
  }, function(choice)
    if choice then
      apply(choice)
    end
  end)
end

--- Populate the quickfix list with all comments in the current project and
--- open it.
--- @return nil
function M.list_comments()
  local root = find_root(vim.api.nvim_get_current_buf())
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  local store, read_err = read_store(root)
  if read_err or not store then
    vim.notify("AgentComments: " .. tostring(read_err), vim.log.levels.ERROR)
    return
  end

  if #store.comments == 0 then
    vim.notify("AgentComments: No comments in project", vim.log.levels.INFO)
    return
  end

  --- @type table<string, string[]>
  local file_cache = {}
  --- @type vim.quickfix.entry[]
  local items = {}

  for _, comment in ipairs(store.comments) do
    local abs = root .. "/" .. comment.path
    if file_cache[abs] == nil then
      local bufnr = vim.fn.bufnr(abs)
      if bufnr ~= -1 and vim.api.nvim_buf_is_loaded(bufnr) then
        file_cache[abs] = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      elseif vim.uv.fs_stat(abs) then
        file_cache[abs] = vim.fn.readfile(abs)
      else
        file_cache[abs] = {}
      end
    end

    local resolved = resolve_comment(comment, file_cache[abs])
    local status = effective_status(comment)
    local qf_type = "E"
    if status == "answered" or status == "resolved" then
      qf_type = "I"
    elseif resolved.status == "stale" then
      qf_type = "W"
    end

    items[#items + 1] = {
      filename = abs,
      lnum = resolved.start_line,
      end_lnum = resolved.end_line,
      col = 1,
      type = qf_type,
      text = format_diagnostic_message(resolved),
    }
  end

  vim.fn.setqflist({}, " ", { title = "Agent Comments", items = items })
  vim.cmd.copen()
end

--- Clear comments in the current project. When `all` is true, removes every
--- comment immediately; otherwise prompts to clear resolved, answered &
--- resolved, or all comments.
--- @param all? boolean
--- @return nil
function M.clear_comments(all)
  local root = find_root(vim.api.nvim_get_current_buf())
  if not root then
    vim.notify(
      "AgentComments: Could not determine project root",
      vim.log.levels.WARN
    )
    return
  end

  local store, read_err = read_store(root)
  if read_err or not store then
    vim.notify("AgentComments: " .. tostring(read_err), vim.log.levels.ERROR)
    return
  end

  if #store.comments == 0 then
    vim.notify("AgentComments: No comments to clear", vim.log.levels.INFO)
    return
  end

  --- @param mode "resolved"|"answered"|"all"
  local function apply(mode)
    if mode == "all" then
      store.comments = {}
    else
      --- @type AgentComment[]
      local kept = {}
      for _, comment in ipairs(store.comments) do
        local status = effective_status(comment)
        local drop = status == "resolved"
          or (mode == "answered" and status == "answered")
        if not drop then
          kept[#kept + 1] = comment
        end
      end
      store.comments = kept
    end

    local ok, write_err = write_store(root, store)
    if not ok then
      vim.notify("AgentComments: " .. tostring(write_err), vim.log.levels.ERROR)
      return
    end

    M.refresh(root)
    local msg = "AgentComments: Cleared all comments"
    if mode == "resolved" then
      msg = "AgentComments: Cleared resolved comments"
    elseif mode == "answered" then
      msg = "AgentComments: Cleared answered and resolved comments"
    end
    vim.notify(msg, vim.log.levels.INFO)
  end

  if all then
    apply("all")
    return
  end

  local resolved_count = 0
  local answered_or_resolved_count = 0
  for _, comment in ipairs(store.comments) do
    local status = effective_status(comment)
    if status == "resolved" then
      resolved_count = resolved_count + 1
      answered_or_resolved_count = answered_or_resolved_count + 1
    elseif status == "answered" then
      answered_or_resolved_count = answered_or_resolved_count + 1
    end
  end

  --- @type { id: "resolved"|"answered"|"all", label: string }[]
  local choices = {}
  if resolved_count > 0 then
    choices[#choices + 1] = {
      id = "resolved",
      label = string.format("Clear resolved comments (%d)", resolved_count),
    }
  end
  if answered_or_resolved_count > resolved_count then
    choices[#choices + 1] = {
      id = "answered",
      label = string.format(
        "Clear answered & resolved comments (%d)",
        answered_or_resolved_count
      ),
    }
  end
  choices[#choices + 1] = {
    id = "all",
    label = string.format("Clear all comments (%d)", #store.comments),
  }

  vim.ui.select(choices, {
    prompt = "Clear agent comments:",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      apply(choice.id)
    end
  end)
end

--------------------------------------------------------------------------------
-- SETUP & USER COMMANDS
--------------------------------------------------------------------------------

--- Register autocmds to keep diagnostics in sync with ".nvim-agent-comments.json".
--- @return nil
function M.setup()
  local group = vim.api.nvim_create_augroup("agent-comments", { clear = true })

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufEnter", "BufWritePost" }, {
    group = group,
    callback = function(args)
      refresh_buffer(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      M.refresh()
    end,
  })

  M.refresh()
end

vim.api.nvim_create_user_command("AgentCommentAdd", function(opts)
  M.add_comment({ opts.line1, opts.line2 })
end, { range = true })

vim.api.nvim_create_user_command("AgentCommentShow", function()
  M.show_comment()
end, {})

vim.api.nvim_create_user_command("AgentCommentEdit", function()
  M.edit_comment()
end, {})

vim.api.nvim_create_user_command("AgentCommentReply", function()
  M.reply_comment()
end, {})

vim.api.nvim_create_user_command("AgentCommentResolve", function()
  M.resolve_comment()
end, {})

vim.api.nvim_create_user_command("AgentCommentDelete", function()
  M.delete_comment()
end, {})

vim.api.nvim_create_user_command("AgentCommentReanchor", function(opts)
  M.reanchor_comment({ opts.line1, opts.line2 })
end, { range = true })

vim.api.nvim_create_user_command("AgentCommentList", function()
  M.list_comments()
end, {})

vim.api.nvim_create_user_command("AgentCommentClear", function(opts)
  M.clear_comments(opts.bang)
end, { bang = true })

vim.api.nvim_create_user_command("AgentCommentRefresh", function()
  M.refresh()
end, {})

return M
