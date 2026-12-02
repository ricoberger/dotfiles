local gofmt = {
  formatCommand = "gofmt",
  formatStdin = true,
}

local goimports = {
  formatCommand = "goimports",
  formatStdin = true,
}

local prettier_cmd =
  "prettier --stdin --stdin-filepath '${INPUT}' ${--range-start:charStart} ${--range-end:charEnd} ${--tab-width:tabSize} ${--use-tabs:!insertSpaces} --config-precedence=file-override --print-width=80"

local prettier = {
  formatCanRange = true,
  formatCommand = prettier_cmd .. " --prose-wrap=always",
  formatStdin = true,
}

local prettier_json = {
  formatCanRange = true,
  formatCommand = prettier_cmd .. " --parser=json",
  formatStdin = true,
}

local prettier_yaml = {
  formatCanRange = true,
  formatCommand = prettier_cmd .. " --prose-wrap=never",
  formatStdin = true,
}

local ruff = {
  formatCommand = "ruff format --no-cache --stdin-filename '${INPUT}'",
  formatStdin = true,
  rootMarkers = {
    "pyproject.toml",
    "setup.py",
    "requirements.txt",
    "ruff.toml",
  },
}

local rustfmt = {
  formatCommand = "rustfmt --emit=stdout",
  formatStdin = true,
}

local stylua = {
  formatCanRange = true,
  -- formatCommand = "stylua --config-path /Users/ricoberger/Documents/GitHub/ricoberger/dotfiles/stylua.toml --color Never ${--range-start:charStart} ${--range-end:charEnd} --stdin-filepath '${INPUT}' -",
  formatCommand = "stylua --search-parent-directories --color Never ${--range-start:charStart} ${--range-end:charEnd} --stdin-filepath '${INPUT}' -",
  formatStdin = true,
  rootMarkers = { "stylua.toml", ".stylua.toml" },
}

local terraformfmt = {
  formatCommand = "terraform fmt -",
  formatStdin = true,
}

local languages = {
  css = { prettier },
  html = { prettier },
  go = { gofmt, goimports },
  javascript = { prettier },
  javascriptreact = { prettier },
  json = { prettier_json },
  jsonc = { prettier },
  lua = { stylua },
  markdown = { prettier },
  python = { ruff },
  rust = { rustfmt },
  terraform = { terraformfmt },
  typescript = { prettier },
  typescriptreact = { prettier },
  yaml = { prettier_yaml },
}

return {
  cmd = {
    "efm-langserver",
    -- "-logfile",
    -- "/Users/ricoberger/Desktop/efm.log",
    -- "-loglevel",
    -- "10",
  },
  init_options = {
    documentFormatting = true,
    documentRangeFormatting = true,
  },
  root_markers = { ".git" },
  filetypes = vim.tbl_keys(languages),
  settings = {
    rootMarkers = { ".git", ".git/" },
    languages = languages,
  },
}
