-- Rex configuration
-- See https://www.superlogical.com/rex/docs/customize/config

--------------------------------------------------------------------------------
-- ACTIONS
--------------------------------------------------------------------------------

local terminal = "com.superlogical.terminal"
local chunk_size = 983040 -- 960 KiB, the maximum for format and blob_read

-- Read the screen and scrollback of a terminal as plain text. Long buffers are
-- returned in chunks, which are read with blob_read until the end is reached.
local function read_scrollback(block_id)
  local res, err = rex.block.call(terminal, "format", {
    block_id = block_id,
    format = "text",
    trim = true,
    unwrap = true,
    max_bytes = chunk_size,
  })
  if not res then
    return nil, err
  end

  local parts = { res.content }
  local offset = #res.content
  local id = res.id -- only set when more output remains

  while id do
    local chunk, cerr = rex.block.call(terminal, "blob_read", {
      block_id = block_id,
      id = id,
      offset = offset,
      max_bytes = chunk_size,
    })
    if not chunk then
      return nil, cerr
    end
    parts[#parts + 1] = chunk.data
    offset = offset + #chunk.data
    if chunk.eof or #chunk.data == 0 then
      break
    end
  end

  return table.concat(parts)
end

-- Write the scrollback of the focused pane to a temporary file and open it in
-- Neovim in a new floating window, similar to Ghostty's "write_screen_file".
-- Neovim is started via an interactive zsh, so that the PATH from ~/.zshrc is
-- available.
rex.action({
  name = "scrollback_open",
  title = "Open Scrollback in Neovim",
  category = "Pane",
  run = function(ctx)
    local text, err = read_scrollback(ctx.block_id)
    if not text then
      rex.log("error", "scrollback_open: " .. tostring(err))
      return
    end

    local path = os.tmpname() .. ".txt"
    local f = assert(io.open(path, "w"))
    f:write(text)
    f:close()

    local _, lerr = rex.session.new_layer({
      bounds = { 0.1, 0.1, 0.8, 0.8 },
      focus = true,
      layout = rex.layout.block({
        flavor = "com.superlogical.terminal.shell",
        options = {
          shell = "none",
          command = { "zsh", "-ic", 'exec nvim + "$1"', "zsh", path },
        },
      }),
    })
    if lerr then
      rex.log("error", "scrollback_open: " .. tostring(lerr))
    end
  end,
})

--------------------------------------------------------------------------------
-- SIDEBAR
--------------------------------------------------------------------------------

-- Sidebars on the right of the current tab, rendered by ~/.local/bin/rex-sidebar,
-- which opens larger views (files, diffs, logs, ...) in a floating layer via
-- the "sidebar_float" action:
--   - git: the git status, the commits and the pull request of the focused
--     pane's directory
--   - inbox: alerts, unread Slack activity, recent pull requests and Jira work
--     items
-- Only one sidebar is open at a time: opening one closes the other.

local shell = "com.superlogical.terminal.shell"
local sidebar_bin = os.getenv("HOME") .. "/.local/bin/rex-sidebar"
local sidebar_prefix = "sidebar:"
local sidebar_columns = 64

-- Command that runs argv in dir via an interactive zsh, so that the PATH from
-- ~/.zshrc is available.
local function zsh_command(dir, argv)
  local cmd = { "zsh", "-ic", 'cd -- "$1"; shift; exec "$@"', "zsh", dir }
  for _, arg in ipairs(argv) do
    cmd[#cmd + 1] = arg
  end
  return cmd
end

-- Directory of a terminal: the one the shell reported (a file:// URL), or the
-- one of the program running in the foreground.
local function block_dir(block_id)
  local res = rex.block.call(terminal, "pwd", { block_id = block_id })
  if res and res.pwd and res.pwd ~= "" then
    local path = res.pwd:gsub("^file://[^/]*", "")
    return (
      path:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
      end)
    )
  end
  local proc = rex.block.call(terminal, "process", { block_id = block_id })
  return proc and proc.foreground and proc.foreground.cwd or os.getenv("HOME")
end

-- Position of a block in a layout, as [x, y, w, h] fractions of the window.
local function block_rect(node, block_id)
  if not node then
    return nil
  end
  if node.block_id == block_id then
    return node.rect
  end
  if node.split then
    return block_rect(node.split.before, block_id)
      or block_rect(node.split.after, block_id)
  end
end

-- A sidebar pane, labeled "sidebar:<kind>:<name>".
local function sidebar_pane(kind, name, dir)
  return rex.layout.block({
    flavor = shell,
    label = sidebar_prefix .. kind .. ":" .. name,
    options = {
      shell = "none",
      command = zsh_command(dir, { sidebar_bin, name }),
    },
  })
end

-- Layouts of the sidebars.
local sidebars = {
  git = function(dir)
    return rex.layout.vertical(
      1 / 3,
      sidebar_pane("git", "git-status", dir),
      rex.layout.vertical(
        0.5,
        sidebar_pane("git", "git-commits", dir),
        sidebar_pane("git", "pr", dir)
      )
    )
  end,
  inbox = function()
    return sidebar_pane("inbox", "inbox", os.getenv("HOME"))
  end,
}

-- The active window and its tiled layer.
local function tiled_layer()
  local view, err = rex.session.view({})
  if not view then
    return nil, nil, err
  end
  local window
  for _, w in ipairs(view.windows or {}) do
    if w.window_id == view.active_window_id then
      window = w
    end
  end
  for _, l in ipairs(window and window.layers or {}) do
    if l.kind == "tiled" then
      return window, l
    end
  end
  return window, nil
end

-- Close any open sidebar in LAYER and return the kind of the closed sidebar
-- (if any) and a set of closed block IDs.
local function close_sidebars(session_id, layer)
  local open
  local closed = {}
  for _, b in ipairs(layer.blocks or {}) do
    if b.label and b.label:sub(1, #sidebar_prefix) == sidebar_prefix then
      open = b.label:sub(#sidebar_prefix + 1):match("^([^:]+)")
      closed[b.block_id] = true
      rex.call("block.close", {
        session_id = session_id,
        block_id = b.block_id,
      })
    end
  end
  return open, closed
end

-- Ratio of the main area to leave about sidebar_columns columns for a sidebar.
local function sidebar_ratio(layer, block_id)
  local ratio = 0.75
  local size = rex.block.call(terminal, "size", { block_id = block_id })
  local rect = block_rect(layer.layout, block_id)
  if size and size.columns and rect and rect[3] > 0 then
    local total = size.columns / rect[3]
    ratio = math.min(math.max(1 - sidebar_columns / total, 0.5), 0.95)
  end
  return ratio
end

-- Open a sidebar of KIND on the right of the active tab's tiled layer.
local function open_sidebar(window, layer, block_id, kind, dir, ratio)
  ratio = ratio or sidebar_ratio(layer, block_id)
  local root = layer.layout
  local split, serr = rex.session.new_split({
    anchor_id = root.split and root.split.split_id or root.block_id,
    direction = "horizontal",
    side = "after",
    ratio = ratio,
    focus = false,
    layout = sidebars[kind](dir),
  })
  if serr then
    return nil, serr
  end

  -- Autobalance splits (Rex setting) evens out the panes after the split is
  -- created, so set the width of the sidebar again once that happened.
  if split and split.block_ids and split.block_ids[1] then
    rex.exec({ "sleep", "0.3" })
    rex.session.resize_pane({
      direction = "horizontal",
      before_block_id = block_id,
      after_block_id = split.block_ids[1],
      ratio = ratio,
    })
  end
  return split
end

-- Open or close a sidebar in the current tab. A sidebar of another kind is
-- replaced.
rex.action({
  name = "sidebar_toggle",
  title = "Toggle Sidebar",
  category = "Pane",
  -- kind: "git" (default) or "inbox"
  -- dir: directory for the git sidebar (default: the focused pane's directory)
  args = { kind = "string?", dir = "string?" },
  run = function(ctx, args)
    local kind = args.kind or "git"
    if not sidebars[kind] then
      rex.log("error", "sidebar_toggle: unknown kind " .. tostring(kind))
      return
    end

    local window, layer, err = tiled_layer()
    if err then
      rex.log("error", "sidebar_toggle: " .. tostring(err))
      return
    end
    if not layer or not layer.layout then
      return
    end

    -- Compute the ratio before mutating the layout, while the terminal's
    -- reported column count and its layout rect fraction are still in sync.
    local ratio = sidebar_ratio(layer, ctx.block_id or window.focused_block_id)

    -- Close the open sidebar. When it is of the requested kind, this toggles
    -- it off; otherwise the requested sidebar is opened instead.
    local open, closed = close_sidebars(ctx.session_id, layer)
    if open == kind then
      return
    end
    if open then
      window, layer, err = tiled_layer()
      if not layer or not layer.layout then
        rex.log("error", "sidebar_toggle: " .. tostring(err))
        return
      end
    end

    -- Split the whole tab, so that the sidebar spans the full height, and
    -- give it about sidebar_columns columns. When the focused pane was part
    -- of the closed sidebar, use the pane focused now.
    local block_id = ctx.block_id
    if not block_id or closed[block_id] then
      block_id = window.focused_block_id
    end

    local dir = args.dir or block_dir(block_id)
    local _, serr = open_sidebar(window, layer, block_id, kind, dir, ratio)
    if serr then
      rex.log("error", "sidebar_toggle: " .. tostring(serr))
    end
  end,
})

-- Run a command in a floating layer, e.g.
--   rex do sidebar_float --args '{"command": ["nvim", "file"], "cwd": "/tmp"}'
rex.action({
  name = "sidebar_float",
  title = "Run Command in Floating Layer",
  category = "Pane",
  args = { command = "array", cwd = "string?" },
  run = function(_, args)
    local argv = { "env", "REX_FLOAT=1" }
    for _, arg in ipairs(args.command) do
      argv[#argv + 1] = arg
    end
    local layer, err = rex.session.new_layer({
      bounds = { 0.1, 0.1, 0.8, 0.8 },
      focus = true,
      layout = rex.layout.block({
        flavor = shell,
        options = {
          shell = "none",
          command = zsh_command(args.cwd or os.getenv("HOME"), argv),
        },
      }),
    })
    if err then
      rex.log("error", "sidebar_float: " .. tostring(err))
      return
    end
    return { block_id = layer.block_ids and layer.block_ids[1] }
  end,
})

--------------------------------------------------------------------------------
-- SESSION / LAYOUT PRESETS
--------------------------------------------------------------------------------

-- Find a session by its exact label.
local function find_session_by_label(label)
  local res, err = rex.call("session.list", {})
  if not res then
    return nil, err
  end
  for _, s in ipairs(res.sessions or {}) do
    if s.label == label then
      return s
    end
  end
  return nil
end

-- Switch the active Rex client to SESSION_ID when invoked from a client.
local function select_session(ctx, session_id)
  if ctx.client_id then
    rex.client.queue("session.select", { session_id = session_id })
  end
end

-- Shorten HOME prefix to "~" for display in pickers.
local function short_path(path, home)
  if path == home then
    return "~"
  end
  if path:sub(1, #home + 1) == home .. "/" then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

-- Default session label derived from a directory path: "<org>/<repo>" for
-- GitHub clones, otherwise the directory's basename.
local function default_session_label(dir, home)
  local gh = home .. "/Documents/GitHub/"
  if dir:sub(1, #gh) == gh then
    return dir:sub(#gh + 1)
  end
  return dir:match("([^/]+)/?$") or dir
end

-- Pick a working directory: current pane directory first, followed by the same
-- directories as the "cdp" shell function (Desktop, Documents, Downloads and
-- GitHub repositories), plus arbitrary typed paths.
local function pick_dir(current_dir)
  local home = os.getenv("HOME")
  local gh = home .. "/Documents/GitHub"
  local items = {}
  local seen = {}

  local function add(path, title, detail)
    if not path or path == "" or seen[path] then
      return
    end
    seen[path] = true
    items[#items + 1] = {
      id = path,
      title = title or default_session_label(path, home),
      subtitle = short_path(path, home),
      icon = "folder",
      detail = detail,
    }
  end

  add(current_dir, nil, "current")
  add(home .. "/Desktop", "Desktop")
  add(home .. "/Documents", "Documents")
  add(home .. "/Downloads", "Downloads")

  local res = rex.exec({
    "find",
    gh,
    "-type",
    "d",
    "-maxdepth",
    "2",
    "-mindepth",
    "2",
  })
  if res and res.ok then
    local repos = {}
    for line in res.stdout:gmatch("[^\r\n]+") do
      repos[#repos + 1] = line
    end
    table.sort(repos)
    for _, repo in ipairs(repos) do
      add(repo)
    end
  end

  local choice, why = rex.ui.pick({
    title = "Working directory",
    placeholder = "Filter directories or type a path",
    items = items,
    allow_other = true,
  })
  if choice == nil then
    if why ~= "cancelled" then
      rex.log("warn", "session_preset: " .. tostring(why))
    end
    return nil
  end
  if type(choice) == "table" then
    local path = choice.text
    if path:sub(1, 2) == "~/" then
      path = home .. path:sub(2)
    elseif path == "~" then
      path = home
    end
    return path
  end
  return choice
end

-- Create or switch to predefined sessions ("main", "ipad", "dev") or apply the
-- dev layout (left + right shell + git sidebar) to the current tab.
rex.action({
  name = "session_preset",
  title = "Open Session / Layout Preset…",
  category = "Session",
  args = { preset = "string?", dir = "string?", name = "string?" },
  run = function(ctx, args)
    local home = os.getenv("HOME")
    local preset = args.preset
    if not preset then
      local why
      preset, why = rex.ui.pick({
        title = "Session / Layout Preset",
        placeholder = "Choose a preset",
        items = {
          { id = "main", title = "main", icon = "terminal" },
          { id = "ipad", title = "ipad", icon = "terminal" },
          { id = "dev", title = "dev", icon = "terminal" },
          { id = "dev-layout", title = "dev-layout", icon = "code" },
        },
      })
      if preset == nil then
        if why ~= "cancelled" then
          rex.log("warn", "session_preset: " .. tostring(why))
        end
        return
      end
    end

    local window, layer = tiled_layer()
    local ratio = 0.75
    if layer and layer.layout and ctx.block_id then
      ratio = sidebar_ratio(layer, ctx.block_id)
    end

    if preset == "main" then
      local existing = find_session_by_label("main")
      if existing then
        select_session(ctx, existing.session_id)
        return { session_id = existing.session_id }
      end
      local res, err = rex.call("session.create", {
        label = "main",
        initial_windows = {
          {
            layout = rex.layout.horizontal(
              ratio,
              rex.layout.block({
                flavor = shell,
                options = { cwd = home, initial_input = "fzftasks\r" },
              }),
              sidebars.inbox()
            ),
          },
        },
      })
      if not res then
        rex.log("error", "session_preset: " .. tostring(err))
        return
      end
      select_session(ctx, res.session_id)
      return { session_id = res.session_id }
    end

    if preset == "ipad" then
      local existing = find_session_by_label("ipad")
      if existing then
        select_session(ctx, existing.session_id)
        return { session_id = existing.session_id }
      end
      local res, err = rex.call("session.create", {
        label = "ipad",
        initial_windows = {
          {
            layout = rex.layout.block({
              flavor = shell,
              options = { cwd = home, initial_input = "rex-sidebar inbox\r" },
            }),
          },
        },
      })
      if not res then
        rex.log("error", "session_preset: " .. tostring(err))
        return
      end
      select_session(ctx, res.session_id)
      return { session_id = res.session_id }
    end

    if preset == "dev" then
      local current_dir = ctx.block_id and block_dir(ctx.block_id) or home
      local dir = args.dir or pick_dir(current_dir)
      if not dir or dir == "" then
        return
      end
      local label = args.name
      if not label then
        local why
        label, why = rex.ui.input({
          title = "Session name",
          value = default_session_label(dir, home),
          confirm = "Create session",
        })
        if label == nil then
          if why ~= "cancelled" then
            rex.log("warn", "session_preset: " .. tostring(why))
          end
          return
        end
      end
      local create_args = {
        initial_windows = {
          {
            layout = rex.layout.horizontal(
              ratio,
              rex.layout.horizontal(
                0.5,
                rex.layout.block({ flavor = shell, options = { cwd = dir } }),
                rex.layout.block({ flavor = shell, options = { cwd = dir } })
              ),
              sidebars.git(dir)
            ),
          },
        },
      }
      if label ~= "" then
        create_args.label = label
      end
      local res, err = rex.call("session.create", create_args)
      if not res then
        rex.log("error", "session_preset: " .. tostring(err))
        return
      end
      select_session(ctx, res.session_id)
      return { session_id = res.session_id }
    end

    if preset == "dev-layout" then
      if not layer or not layer.layout then
        return
      end
      local open, closed = close_sidebars(ctx.session_id, layer)
      if open then
        window, layer = tiled_layer()
        if not layer or not layer.layout then
          return
        end
      end

      local block_id = ctx.block_id
      if not block_id or closed[block_id] then
        block_id = window.focused_block_id
      end
      local dir = args.dir or block_dir(block_id)

      local _, serr = rex.session.new_split({
        anchor_id = block_id,
        direction = "horizontal",
        side = "after",
        ratio = 0.5,
        focus = false,
        layout = rex.layout.block({ flavor = shell, options = { cwd = dir } }),
      })
      if serr then
        rex.log("error", "session_preset: " .. tostring(serr))
        return
      end

      window, layer = tiled_layer()
      if not layer or not layer.layout then
        return
      end
      local _, gerr = open_sidebar(window, layer, block_id, "git", dir, ratio)
      if gerr then
        rex.log("error", "session_preset: " .. tostring(gerr))
      end
      return
    end

    rex.log("error", "session_preset: unknown preset " .. tostring(preset))
  end,
})

--------------------------------------------------------------------------------
-- GO TO ANYTHING
--------------------------------------------------------------------------------

-- Minimize all floating panes of the current tab, then open "Go to Anything",
-- so the same key hides the floating panes (e.g. subagent workers) and opens
-- one of them.
rex.action({
  name = "floating_go_to",
  title = "Minimize Floating Panes and Go to Anything",
  category = "Pane",
  run = function(ctx, args)
    local view, err = rex.session.view({})
    if not view then
      rex.log("error", "floating_go_to: " .. tostring(err))
    end
    for _, w in ipairs(view and view.windows or {}) do
      if w.window_id == view.active_window_id then
        for _, l in ipairs(w.layers or {}) do
          if l.kind == "floating" and l.state ~= "minimized" then
            rex.session.set_layer_state({
              layer_id = l.layer_id,
              state = "minimized",
            })
          end
        end
      end
    end
    rex.client.queue("pane.go_to")
  end,
})

--------------------------------------------------------------------------------
-- DEFAULT SHORTCUTS
--------------------------------------------------------------------------------

-- Rex has no option to clear all default shortcuts, so we unbind every default
-- key listed in https://www.superlogical.com/rex/docs/reference/mac-actions.
-- Run "rex keymap" after a Rex update to check for new defaults.
local defaults = {
  "alt+cmd+down",
  "alt+cmd+enter",
  "alt+cmd+left",
  "alt+cmd+m",
  "alt+cmd+right",
  "alt+cmd+up",
  "alt+cmd+w",
  "alt+left",
  "alt+right",
  "alt+shift+cmd+down",
  "alt+shift+cmd+enter",
  "alt+shift+cmd+left",
  "alt+shift+cmd+right",
  "alt+shift+cmd+u",
  "alt+shift+cmd+up",
  "cmd+-",
  "cmd+,",
  "cmd+.",
  "cmd+/",
  "cmd+=",
  "cmd+[",
  "cmd+]",
  "cmd+[Digit0]",
  "cmd+[Digit1]",
  "cmd+[Digit2]",
  "cmd+[Digit3]",
  "cmd+[Digit4]",
  "cmd+[Digit5]",
  "cmd+[Digit6]",
  "cmd+[Digit7]",
  "cmd+[Digit8]",
  "cmd+[Digit9]",
  "cmd+backspace",
  "cmd+d",
  "cmd+down",
  "cmd+enter",
  "cmd+f",
  "cmd+g",
  "cmd+k",
  "cmd+left",
  "cmd+n",
  "cmd+r",
  "cmd+right",
  "cmd+t",
  "cmd+up",
  "cmd+w",
  "ctrl+cmd+f",
  "ctrl+cmd+i",
  "ctrl+shift+tab",
  "ctrl+tab",
  "shift+cmd+,",
  "shift+cmd+.",
  "shift+cmd+=",
  "shift+cmd+[",
  "shift+cmd+]",
  "shift+cmd+d",
  "shift+cmd+down",
  "shift+cmd+enter",
  "shift+cmd+g",
  "shift+cmd+left",
  "shift+cmd+n",
  "shift+cmd+p",
  "shift+cmd+right",
  "shift+cmd+s",
  "shift+cmd+u",
  "shift+cmd+up",
  "shift+cmd+w",
}

for _, key in ipairs(defaults) do
  rex.unbind(key)
end

--------------------------------------------------------------------------------
-- KEYBINDINGS
--------------------------------------------------------------------------------

-- Mirrors the keybindings from the Ghostty configuration
-- (.config/ghostty/config).

-- Windows
rex.bind("cmd+n", "client.window.new")
rex.bind("cmd+w", "client.close")
rex.bind("shift+cmd+w", "client.window.close")
rex.bind("ctrl+cmd+f", "client.window.fullscreen.toggle")

-- Sessions
rex.bind("cmd+s>n", "session.new")
rex.bind("cmd+s>r", "session.rename")
rex.bind("cmd+s>s", "session.switch")
rex.bind("cmd+s>c", "session.close")
rex.bind("cmd+s>f", "session.refresh")
rex.bind("cmd+s>p", "session_preset")

-- Tabs
rex.bind("cmd+t", "client.tab.new")
rex.bind("alt+cmd+right", "client.tab.next")
rex.bind("alt+cmd+left", "client.tab.previous")

for i = 1, 9 do
  rex.bind("cmd+[Digit" .. i .. "]", "client.tab.goto", { index = i })
end

-- Splits
rex.bind("cmd+d", "pane.split.right")
rex.bind("shift+cmd+d", "pane.split.down")
rex.bind("shift+cmd+enter", "pane.zoom")

rex.bind("ctrl+cmd+left", "pane.focus.left")
rex.bind("ctrl+cmd+right", "pane.focus.right")
rex.bind("ctrl+cmd+up", "pane.focus.up")
rex.bind("ctrl+cmd+down", "pane.focus.down")

rex.bind("shift+cmd+left", "pane.resize", { direction = "left" })
rex.bind("shift+cmd+right", "pane.resize", { direction = "right" })
rex.bind("shift+cmd+up", "pane.resize", { direction = "up" })
rex.bind("shift+cmd+down", "pane.resize", { direction = "down" })

-- Font size
rex.bind("shift+cmd+=", "client.font.increase")
rex.bind("cmd+=", "client.font.increase")
rex.bind("cmd+-", "client.font.decrease")
rex.bind("cmd+0", "client.font.reset")

-- Misc
rex.bind("cmd+p", "client.palette.toggle")
rex.bind("cmd+b", "floating_go_to")
rex.bind("cmd+a", "client.sidebar.activity.toggle")
rex.bind("cmd+g", "sidebar_toggle", { kind = "git" })
rex.bind("cmd+i", "sidebar_toggle", { kind = "inbox" })
rex.bind("cmd+f", "scrollback_open")
rex.bind("cmd+,", "client.settings")

--------------------------------------------------------------------------------
-- RESUME RULES
--------------------------------------------------------------------------------

-- Trust Program Resume Protocol (OSC 7577) reports from fzftasks and
-- rex-sidebar so long-lived task, inbox, and sidebar panes come back after a
-- Rex restart or reboot.
rex.set("resume.trust.fzftasks", {
  command = { "fzftasks" },
})
rex.set("resume.trust.fzftasks_run", {
  command = { "fzftasks", "__run", "--key-hex", rex.match.id },
})
rex.set("resume.trust.rex_sidebar", {
  command = {
    "rex-sidebar",
    { "inbox", "git-status", "git-commits", "pr" },
  },
})
