return {
  cmd = { "vscode-json-language-server", "--stdio" },
  filetypes = { "json", "jsonc" },
  init_options = {
    provideFormatter = false,
  },
  root_markers = { ".git" },
  settings = {
    json = {
      validate = {
        enable = true,
      },
    },
  },
}
