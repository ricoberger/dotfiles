local M = {}

-- Pattern of the active multicursor session. Kept in a module-local instead of
-- the "/" search register so that placing cursors neither highlights every
-- match (which would drown out the cursor markers) nor clobbers the user's own
-- search when they later press "/". add_next reuses it to keep matching the
-- session's pattern across presses.
local last_pattern

local mc_ns = vim.api.nvim_create_namespace("nvim.multicursor")

-- Place an extra cursor at { row (1-based), col (0-based) }. Cursors are
-- extmarks in the "nvim.multicursor" namespace (see ":help mcursor-api");
-- setting one adds a cursor unless one is already there.
local function add_cursor(row, col)
  vim.api.nvim_buf_set_extmark(0, mc_ns, row - 1, col, {})
end

-- Multiple cursors are provided by Neovim's built-in multicursor support
-- (see ":help multicursor"), so no plugin is required. The built-in commands
-- already cover most operations:
--
--   Q                   Toggle a cursor at the current position.
--   {Visual}Q           Place a cursor on each line of the selection.
--   zq{motion}          Place a cursor at every target of {motion} (e.g. zq*).
--   {Visual}zq{motion}  Same, limited to the Visual selection.
--   q=                  Toggle 'follow' mode (motions replay per cursor).
--   1q= / 2q=           Enable / disable 'follow' mode.
--   ]C / [C             Jump to the next / previous cursor (also after clear).
--   gQ                  Restore the previous multicursors.
--   g<c-a>              Insert an ascending counter at each cursor.
--   <c-l>               Clear all cursors (and the search highlight).
--
-- The keymaps below reproduce the behaviour of the multicursor.nvim plugin
-- that is not available through a single built-in key:
--
--   <c-k>        Add a cursor on the line above (keeping the current column).
--   <c-j>        Add a cursor on the line below (keeping the current column).
--   <c-n>        Add a cursor for the next occurrence of the word under the
--                cursor (or the Visual selection).
--   <c-a>        Add a cursor for all occurrences of the word under the cursor
--                (or the Visual selection) in the buffer.
--   <c-h>        Add a cursor for every match of a provided pattern within the
--                Visual selection (or the whole buffer in Normal mode).

-- Build the search pattern for the current context: the word under the cursor
-- in Normal mode or a literal (very-nomagic) match of the Visual selection.
-- Returns nil when there is nothing to match.
local function search_pattern()
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    local region =
      vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = mode })
    local text = table.concat(region, "\n")
    if text == "" then
      return nil
    end
    return "\\V" .. vim.fn.escape(text, "\\")
  end
  local word = vim.fn.expand("<cword>")
  if word == "" then
    return nil
  end
  return "\\V\\<" .. vim.fn.escape(word, "\\") .. "\\>"
end

-- Return the target line range for the current mode: the Visual selection or,
-- in Normal mode, the whole buffer. Leaves Visual mode synchronously.
local function range()
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    local p1, p2 = vim.fn.getpos("v"), vim.fn.getpos(".")
    vim.api.nvim_feedkeys(vim.keycode("<esc>"), "nx", false)
    return math.min(p1[2], p2[2]), math.max(p1[2], p2[2])
  end
  return 1, vim.fn.line("$")
end

-- Place a cursor at every match of the pattern within the line range, keeping
-- the primary cursor on the match at (or nearest after) the current position
-- so the viewport stays put, and enable follow-mode.
local function match_cursors(pattern, sline, eline)
  ---@type { lnum: integer, byteidx: integer, text: string }[]
  local matches = vim.fn.matchbufline("%", pattern, sline, eline)
  if #matches == 0 then
    return
  end
  last_pattern = pattern
  local cur = vim.api.nvim_win_get_cursor(0)
  local primary = 1
  for i, m in ipairs(matches) do
    local len = math.max(#m.text, 1)
    if
      m.lnum == cur[1]
      and cur[2] >= m.byteidx
      and cur[2] < m.byteidx + len
    then
      primary = i
      break
    end
    if m.lnum > cur[1] or (m.lnum == cur[1] and m.byteidx >= cur[2]) then
      primary = i
      break
    end
  end
  vim.api.nvim_win_set_cursor(
    0,
    { matches[primary].lnum, matches[primary].byteidx }
  )
  for i, m in ipairs(matches) do
    if i ~= primary then
      add_cursor(m.lnum, m.byteidx)
    end
  end
  vim.bo.follow = true
end

-- Whether a multicursor session is currently active (cursors exist).
local function session_active()
  return #vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, { limit = 1 }) > 0
end

-- Add a cursor on the line above / below, keeping the current column, advance
-- the primary cursor to it so the viewport follows, and enable 'follow' mode.
local function add_line_cursor(delta)
  return function()
    local pos = vim.api.nvim_win_get_cursor(0)
    local row, col = pos[1], pos[2]
    local target = row + delta
    if target < 1 or target > vim.fn.line("$") then
      return
    end
    add_cursor(row, col)
    local target_col = math.min(col, math.max(#vim.fn.getline(target) - 1, 0))
    vim.api.nvim_win_set_cursor(0, { target, target_col })
    vim.bo.follow = true
  end
end

-- Create a cursor for the next occurrence of the word under the cursor (or the
-- Visual selection), advance the primary cursor to it so the viewport follows,
-- and enable 'follow' mode. Repeated presses add cursors incrementally.
local function add_next()
  local mode = vim.fn.mode()
  local visual = mode == "v" or mode == "V" or mode == "\22"
  -- While a multicursor session is already active, keep matching the session's
  -- stored pattern instead of recomputing it from the word under the cursor,
  -- so a session started from a Visual selection keeps matching the whole
  -- selection rather than falling back to the leading word.
  local active = session_active()
  local pattern = (not visual and active) and last_pattern or search_pattern()
  if not pattern then
    return
  end
  if visual then
    -- Put the primary cursor on the start of the selection (where the matched
    -- text begins) rather than where the cursor happens to sit after leaving
    -- Visual mode (its end).
    local a, b = vim.fn.getpos("v"), vim.fn.getpos(".")
    local s = (a[2] < b[2] or (a[2] == b[2] and a[3] <= b[3])) and a or b
    vim.api.nvim_feedkeys(vim.keycode("<esc>"), "nx", false)
    vim.api.nvim_win_set_cursor(0, { s[2], s[3] - 1 })
  elseif not active then
    -- On a fresh Normal-mode start, snap the primary to the start of the word
    -- so it lands on the match boundary (matching every occurrence).
    vim.fn.search(pattern, "bcW")
  end
  last_pattern = pattern
  ---@type { lnum: integer, byteidx: integer }[]
  local matches = vim.fn.matchbufline("%", pattern, 1, "$")
  if #matches > 0 then
    -- Positions already covered by a cursor: the primary and every extra. The
    -- primary counts even though it has no extmark, so wrapping never places a
    -- duplicate cursor on top of it.
    local covered = {}
    local pr = vim.api.nvim_win_get_cursor(0)
    covered[pr[1] .. ":" .. pr[2]] = true
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, mc_ns, 0, -1, {})) do
      covered[(m[2] + 1) .. ":" .. m[3]] = true
    end
    -- Walk the matches starting after the primary cursor and wrapping around,
    -- then leave an extra cursor behind and move the primary onto the first
    -- uncovered match. When every match is covered this is a no-op.
    local after, wrapped = {}, {}
    for _, m in ipairs(matches) do
      if m.lnum > pr[1] or (m.lnum == pr[1] and m.byteidx > pr[2]) then
        after[#after + 1] = m
      else
        wrapped[#wrapped + 1] = m
      end
    end
    vim.list_extend(after, wrapped)
    for _, m in ipairs(after) do
      if not covered[m.lnum .. ":" .. m.byteidx] then
        add_cursor(pr[1], pr[2])
        vim.api.nvim_win_set_cursor(0, { m.lnum, m.byteidx })
        break
      end
    end
  end
  vim.bo.follow = true
end

-- Create a cursor for all occurrences of the word under the cursor (or the
-- Visual selection) in the buffer and enable follow-mode.
local function add_all()
  local mode = vim.fn.mode()
  local visual = mode == "v" or mode == "V" or mode == "\22"
  local pattern = search_pattern()
  if not pattern then
    return
  end
  if visual then
    local a, b = vim.fn.getpos("v"), vim.fn.getpos(".")
    local s = (a[2] < b[2] or (a[2] == b[2] and a[3] <= b[3])) and a or b
    vim.api.nvim_feedkeys(vim.keycode("<esc>"), "nx", false)
    vim.api.nvim_win_set_cursor(0, { s[2], s[3] - 1 })
  end
  match_cursors(pattern, 1, vim.fn.line("$"))
end

-- Create a cursor for every match of a provided pattern within the Visual
-- selection (or the whole buffer in Normal mode) and enable follow-mode.
local function add_match()
  local sline, eline = range()
  vim.ui.input({ prompt = "Match: " }, function(pattern)
    if not pattern or pattern == "" then
      return
    end
    match_cursors(pattern, sline, eline)
  end)
end

function M.setup()
  vim.keymap.set("n", "<c-k>", add_line_cursor(-1))
  vim.keymap.set("n", "<c-j>", add_line_cursor(1))
  vim.keymap.set({ "n", "x" }, "<c-n>", add_next)
  vim.keymap.set({ "n", "x" }, "<c-a>", add_all)
  vim.keymap.set({ "n", "x" }, "<c-h>", add_match)
end

return M
