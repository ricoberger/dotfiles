local M = {}

local palettes = {
  macchiato = {
    rosewater = "#f4dbd6",
    flamingo = "#f0c6c6",
    pink = "#f5bde6",
    mauve = "#c6a0f6",
    red = "#ed8796",
    maroon = "#ee99a0",
    peach = "#f5a97f",
    yellow = "#eed49f",
    green = "#a6da95",
    teal = "#8bd5ca",
    sky = "#91d7e3",
    sapphire = "#7dc4e4",
    blue = "#8aadf4",
    lavender = "#b7bdf8",
    text = "#cad3f5",
    subtext1 = "#b8c0e0",
    subtext0 = "#a5adcb",
    overlay2 = "#939ab7",
    overlay1 = "#8087a2",
    overlay0 = "#6e738d",
    surface2 = "#5b6078",
    surface1 = "#494d64",
    surface0 = "#363a4f",
    base = "#24273a",
    mantle = "#1e2030",
    crust = "#181926",
  },
  latte = {
    rosewater = "#dc8a78",
    flamingo = "#dd7878",
    pink = "#ea76cb",
    mauve = "#8839ef",
    red = "#d20f39",
    maroon = "#e64553",
    peach = "#fe640b",
    yellow = "#df8e1d",
    green = "#40a02b",
    teal = "#179299",
    sky = "#04a5e5",
    sapphire = "#209fb5",
    blue = "#1e66f5",
    lavender = "#7287fd",
    text = "#4c4f69",
    subtext1 = "#5c5f77",
    subtext0 = "#6c6f85",
    overlay2 = "#7c7f93",
    overlay1 = "#8c8fa1",
    overlay0 = "#9ca0b0",
    surface2 = "#acb0be",
    surface1 = "#bcc0cc",
    surface0 = "#ccd0da",
    base = "#eff1f5",
    mantle = "#e6e9ef",
    crust = "#dce0e8",
  },
}

local function hex_to_rgb(hex)
  hex = hex:gsub("#", "")
  return tonumber(hex:sub(1, 2), 16),
    tonumber(hex:sub(3, 4), 16),
    tonumber(hex:sub(5, 6), 16)
end

local function blend(fg, bg, alpha)
  local fr, fg_, fb = hex_to_rgb(fg)
  local br, bg_, bb = hex_to_rgb(bg)
  local function channel(f, b)
    return math.floor(
      math.min(math.max(0, alpha * f + (1 - alpha) * b), 255) + 0.5
    )
  end
  return string.format(
    "#%02x%02x%02x",
    channel(fr, br),
    channel(fg_, bg_),
    channel(fb, bb)
  )
end

local function set_terminal_colors(c, is_light)
  local term_colors = {
    [0] = is_light and c.subtext1 or c.surface1,
    [1] = c.red,
    [2] = c.green,
    [3] = c.yellow,
    [4] = c.blue,
    [5] = c.pink,
    [6] = c.teal,
    [7] = is_light and c.surface2 or c.subtext1,
    [8] = is_light and c.subtext0 or c.surface2,
    [9] = c.red,
    [10] = c.green,
    [11] = c.yellow,
    [12] = c.blue,
    [13] = c.pink,
    [14] = c.teal,
    [15] = is_light and c.surface1 or c.subtext0,
  }
  for idx, color in pairs(term_colors) do
    vim.g["terminal_color_" .. idx] = color
  end
end

local function build(c)
  -- Monoglow-style accent & monochrome ramp mapped onto Catppuccin:
  -- Mostly neutral monochrome tiers (text -> subtext1 -> subtext0 -> overlay2
  -- -> overlay1 -> overlay0) with a single "glow" accent (blue) for operators,
  -- search, matching parens, and popup selection.
  local glow = c.blue

  local highlights = {
    -- Core editor UI
    Normal = { fg = c.text, bg = c.base },
    NormalNC = { link = "Normal" },
    NormalSB = { fg = c.text, bg = c.crust },
    NormalFloat = { fg = c.text, bg = c.mantle },
    FloatBorder = { fg = c.surface2, bg = c.mantle },
    FloatTitle = { fg = c.overlay2, bg = c.mantle, bold = true },
    FloatFooter = { fg = c.overlay1, bg = c.mantle },

    Cursor = { fg = c.base, bg = c.text },
    lCursor = { link = "Cursor" },
    CursorIM = { link = "Cursor" },
    TermCursor = { link = "Cursor" },
    MCursor = { fg = c.crust, bg = glow, bold = true },
    MCursorVisual = { bg = blend(glow, c.base, 0.25) },

    CursorLine = { bg = blend(c.surface0, c.base, 0.64) },
    CursorColumn = { link = "CursorLine" },
    ColorColumn = { bg = c.surface0 },
    Conceal = { fg = c.overlay1 },
    LineNr = { fg = c.surface1 },
    LineNrAbove = { link = "LineNr" },
    LineNrBelow = { link = "LineNr" },
    CursorLineNr = { fg = c.subtext1, bold = true },
    SignColumn = { fg = c.surface1 },
    FoldColumn = { fg = c.surface2 },
    Folded = { fg = c.overlay0, bg = c.surface0 },
    EndOfBuffer = { fg = c.base },
    NonText = { fg = c.surface2 },
    Whitespace = { fg = c.surface0 },
    SpecialKey = { link = "NonText" },
    WinSeparator = { fg = c.surface0 },
    VertSplit = { link = "WinSeparator" },
    MatchParen = { fg = glow, bold = true },

    Visual = { bg = c.surface1 },
    VisualNOS = { link = "Visual" },
    Search = { fg = glow, bold = true },
    IncSearch = { fg = c.crust, bg = glow, bold = true },
    CurSearch = { link = "IncSearch" },
    Substitute = { link = "Search" },
    QuickFixLine = { bg = c.surface1, bold = true },

    Pmenu = { fg = c.text, bg = c.mantle },
    PmenuSel = { fg = c.crust, bg = glow, bold = true },
    PmenuKind = { fg = c.subtext1, bg = c.mantle },
    PmenuKindSel = { fg = c.crust, bg = glow, bold = true },
    PmenuExtra = { fg = c.overlay0, bg = c.mantle },
    PmenuExtraSel = { fg = c.crust, bg = glow },
    PmenuSbar = { bg = c.surface0 },
    PmenuThumb = { bg = c.surface2 },
    PmenuMatch = { fg = glow, bold = true },
    PmenuMatchSel = { fg = c.crust, bg = glow, bold = true },
    WildMenu = { link = "PmenuSel" },

    StatusLine = { fg = c.overlay2, bg = c.mantle },
    StatusLineNC = { fg = c.surface2, bg = c.mantle },
    TabLine = { fg = c.overlay0, bg = c.crust },
    TabLineFill = { bg = c.mantle },
    TabLineSel = { fg = c.text, bg = c.surface0, bold = true },
    WinBar = { link = "StatusLine" },
    WinBarNC = { link = "StatusLineNC" },

    ModeMsg = { fg = c.text, bold = true },
    MoreMsg = { fg = glow },
    Question = { fg = glow },
    MsgArea = { fg = c.text },
    ErrorMsg = { fg = c.red, bold = true },
    WarningMsg = { fg = c.yellow },
    Directory = { fg = c.subtext1 },
    Title = { fg = c.overlay2, bold = true },
    Underlined = { underline = true },
    Ignore = { fg = c.surface1 },
    Error = { fg = c.red },

    SpellBad = { sp = c.red, undercurl = true },
    SpellCap = { sp = c.yellow, undercurl = true },
    SpellLocal = { sp = c.lavender, undercurl = true },
    SpellRare = { sp = c.sapphire, undercurl = true },

    -- Diff & GitSigns
    DiffAdd = { bg = blend(c.green, c.base, 0.18) },
    DiffChange = { bg = blend(c.overlay0, c.base, 0.14) },
    DiffDelete = { bg = blend(c.red, c.base, 0.18) },
    DiffText = { bg = blend(glow, c.base, 0.25) },
    Added = { fg = c.green },
    Changed = { fg = c.yellow },
    Removed = { fg = c.red },
    diffAdded = { fg = c.green },
    diffRemoved = { fg = c.red },
    diffChanged = { fg = c.yellow },
    diffOldFile = { fg = c.overlay2 },
    diffNewFile = { fg = c.subtext1 },
    diffFile = { fg = glow },
    diffLine = { fg = c.overlay0 },
    diffIndexLine = { fg = c.overlay1 },

    GitSignsAdd = { fg = c.green },
    GitSignsChange = { fg = c.yellow },
    GitSignsDelete = { fg = c.red },
    GitSignsCurrentLineBlame = { fg = c.surface2 },
    GitSignsAddPreview = { link = "DiffAdd" },
    GitSignsDeletePreview = { link = "DiffDelete" },
    GitSignsAddInline = { bg = blend(c.green, c.base, 0.36) },
    GitSignsChangeInline = { bg = blend(c.overlay0, c.base, 0.28) },
    GitSignsDeleteInline = { bg = blend(c.red, c.base, 0.36) },

    -- Diagnostics & LSP UI
    DiagnosticError = { fg = c.red },
    DiagnosticWarn = { fg = c.yellow },
    DiagnosticInfo = { fg = c.sapphire },
    DiagnosticHint = { fg = c.lavender },
    DiagnosticOk = { fg = c.green },
    DiagnosticUnderlineError = { sp = c.red, undercurl = true },
    DiagnosticUnderlineWarn = { sp = c.yellow, undercurl = true },
    DiagnosticUnderlineInfo = { sp = c.sapphire, undercurl = true },
    DiagnosticUnderlineHint = { sp = c.lavender, undercurl = true },
    DiagnosticUnderlineOk = { sp = c.green, undercurl = true },
    DiagnosticVirtualTextError = {
      fg = c.red,
      bg = blend(c.red, c.base, 0.095),
      italic = true,
    },
    DiagnosticVirtualTextWarn = {
      fg = c.yellow,
      bg = blend(c.yellow, c.base, 0.095),
      italic = true,
    },
    DiagnosticVirtualTextInfo = {
      fg = c.sapphire,
      bg = blend(c.sapphire, c.base, 0.095),
      italic = true,
    },
    DiagnosticVirtualTextHint = {
      fg = c.lavender,
      bg = blend(c.lavender, c.base, 0.095),
      italic = true,
    },
    DiagnosticVirtualTextOk = {
      fg = c.green,
      bg = blend(c.green, c.base, 0.095),
      italic = true,
    },
    DiagnosticSignError = { fg = c.red },
    DiagnosticSignWarn = { fg = c.yellow },
    DiagnosticSignInfo = { fg = c.sapphire },
    DiagnosticSignHint = { fg = c.lavender },
    DiagnosticSignOk = { fg = c.green },
    DiagnosticFloatingError = { fg = c.red },
    DiagnosticFloatingWarn = { fg = c.yellow },
    DiagnosticFloatingInfo = { fg = c.sapphire },
    DiagnosticFloatingHint = { fg = c.lavender },
    DiagnosticFloatingOk = { fg = c.green },
    DiagnosticUnnecessary = { fg = c.overlay0 },
    DiagnosticDeprecated = { strikethrough = true },

    LspReferenceText = { bg = c.surface1 },
    LspReferenceRead = { bg = c.surface1 },
    LspReferenceWrite = { bg = c.surface1 },
    LspSignatureActiveParameter = { bg = c.surface0, bold = true },
    LspInlayHint = { fg = c.overlay0, bg = blend(c.surface0, c.base, 0.64) },
    LspCodeLens = { fg = c.overlay0 },
    LspCodeLensSeparator = { fg = c.overlay0 },
    ComplHint = { fg = c.overlay0, italic = true },
    ComplHintMore = { fg = c.overlay0, italic = true },
    ComplMatchIns = { fg = c.overlay0 },

    -- Picker (see "lua/core/picker.lua")
    PickerNormal = { bg = c.base },
    PickerBorder = { bg = c.base, fg = c.surface2 },

    -- Explorer marks (see "lua/core/explorer.lua")
    ExplorerMark = { fg = glow },
    ExplorerMarkLine = { bg = c.surface0 },

    -- Statusline (see "lua/core/statusline.lua")
    StatuslineC = { fg = c.text, bg = c.mantle },
    StatuslineCompSepB = { fg = c.overlay1, bg = c.surface0 },
    StatuslineCompSepC = { fg = c.text, bg = c.mantle },
    StatuslineSepBC = { fg = c.surface0, bg = c.mantle },
    StatuslineSepXY = { fg = c.surface0, bg = c.mantle },
    StatuslineDiagError = { fg = c.red, bg = c.surface0 },
    StatuslineDiagWarn = { fg = c.yellow, bg = c.surface0 },
    StatuslineDiagInfo = { fg = c.sapphire, bg = c.surface0 },
    StatuslineDiagHint = { fg = c.lavender, bg = c.surface0 },
    StatuslineDiffAdd = { fg = c.green, bg = c.surface0 },
    StatuslineDiffChange = { fg = c.yellow, bg = c.surface0 },
    StatuslineDiffDelete = { fg = c.red, bg = c.surface0 },

    -- Standard Vim syntax (Monoglow monochrome hierarchy + glowing operators)
    Comment = { fg = c.overlay0, italic = true },
    Todo = { fg = c.lavender, bold = true },

    Operator = { fg = glow },
    Delimiter = { fg = c.text },
    Special = { fg = c.text },
    SpecialChar = { link = "Special" },
    SpecialComment = { link = "Special" },
    Tag = { link = "Special" },
    Debug = { link = "Special" },

    Boolean = { link = "Constant" },
    Constant = { fg = c.subtext1 },
    Number = { link = "Constant" },
    Float = { link = "Constant" },
    String = { fg = c.subtext1 },
    Character = { link = "String" },
    Quote = { link = "String" },

    Function = { fg = c.text },
    Identifier = { fg = c.subtext1 },
    Variable = { fg = c.text },
    Type = { fg = c.subtext1 },
    Structure = { link = "Type" },
    Typedef = { link = "Type" },

    Keyword = { fg = c.overlay1 },
    Statement = { link = "Keyword" },
    Conditional = { link = "Keyword" },
    Repeat = { link = "Keyword" },
    Label = { link = "Keyword" },
    Exception = { link = "Keyword" },
    PreProc = { link = "Keyword" },
    Include = { link = "Keyword" },
    Define = { link = "Keyword" },
    Macro = { link = "Keyword" },
    PreCondit = { link = "Keyword" },
    StorageClass = { link = "Keyword" },

    -- Treesitter highlights (following monoglow/groups/treesitter.lua)
    ["@annotation"] = { link = "PreProc" },
    ["@attribute"] = { fg = c.overlay1 },
    ["@boolean"] = { link = "Boolean" },
    ["@character"] = { link = "Character" },
    ["@character.printf"] = { link = "SpecialChar" },
    ["@character.special"] = { link = "SpecialChar" },
    ["@comment"] = { link = "Comment" },
    ["@comment.documentation"] = { link = "Comment" },
    ["@comment.error"] = { fg = c.red },
    ["@comment.hint"] = { fg = c.lavender },
    ["@comment.info"] = { fg = c.sapphire },
    ["@comment.note"] = { fg = c.sapphire },
    ["@comment.todo"] = { fg = c.lavender, bold = true },
    ["@comment.warning"] = { fg = c.yellow },
    ["@constant"] = { link = "Constant" },
    ["@constant.builtin"] = { fg = c.overlay2 },
    ["@constant.macro"] = { link = "Define" },
    ["@constructor"] = { link = "Delimiter" },
    ["@diff.plus"] = { link = "Added" },
    ["@diff.minus"] = { link = "Removed" },
    ["@diff.delta"] = { link = "Changed" },
    ["@function"] = { fg = c.text },
    ["@function.builtin"] = { fg = c.overlay2 },
    ["@function.call"] = { fg = c.overlay2 },
    ["@function.macro"] = { link = "Macro" },
    ["@function.method"] = { link = "@function" },
    ["@function.method.call"] = { link = "@function.call" },
    ["@keyword"] = { fg = c.overlay1 },
    ["@keyword.conditional"] = { link = "Conditional" },
    ["@keyword.coroutine"] = { link = "@keyword" },
    ["@keyword.debug"] = { link = "Debug" },
    ["@keyword.directive"] = { link = "PreProc" },
    ["@keyword.directive.define"] = { link = "Define" },
    ["@keyword.exception"] = { fg = c.overlay2, bold = true },
    ["@keyword.import"] = { link = "Include" },
    ["@keyword.operator"] = { link = "@operator" },
    ["@keyword.repeat"] = { link = "Repeat" },
    ["@keyword.return"] = { fg = c.overlay2, bold = true },
    ["@keyword.storage"] = { link = "StorageClass" },
    ["@label"] = { fg = c.overlay2 },
    ["@markup"] = { link = "@none" },
    ["@markup.emphasis"] = { italic = true },
    ["@markup.environment"] = { link = "Macro" },
    ["@markup.environment.name"] = { link = "Type" },
    ["@markup.heading"] = { fg = c.text, bold = true },
    ["@markup.italic"] = { italic = true },
    ["@markup.link"] = { fg = c.overlay2 },
    ["@markup.link.label"] = { link = "SpecialChar" },
    ["@markup.link.label.symbol"] = { link = "Identifier" },
    ["@markup.link.url"] = { fg = glow, underline = true },
    ["@markup.list"] = { fg = c.surface2 },
    ["@markup.list.checked"] = { fg = glow },
    ["@markup.list.unchecked"] = { fg = glow },
    ["@markup.math"] = { link = "Special" },
    ["@markup.quote"] = { fg = c.overlay2 },
    ["@markup.raw"] = { link = "String" },
    ["@markup.raw.block"] = { fg = c.text },
    ["@markup.strikethrough"] = { strikethrough = true },
    ["@markup.strong"] = { fg = c.text, bold = true },
    ["@markup.underline"] = { underline = true },
    ["@module"] = { link = "Include" },
    ["@module.builtin"] = { fg = c.overlay2 },
    ["@namespace.builtin"] = { link = "@variable.builtin" },
    ["@none"] = {},
    ["@number"] = { link = "Number" },
    ["@number.float"] = { link = "Float" },
    ["@operator"] = { link = "Operator" },
    ["@property"] = { fg = c.subtext0 },
    ["@punctuation"] = { link = "Delimiter" },
    ["@punctuation.bracket"] = { link = "Delimiter" },
    ["@punctuation.delimiter"] = { link = "Delimiter" },
    ["@punctuation.special"] = { link = "Delimiter" },
    ["@string"] = { link = "String" },
    ["@string.documentation"] = { link = "Comment" },
    ["@string.escape"] = { fg = c.overlay2 },
    ["@string.regexp"] = { fg = c.overlay2 },
    ["@string.special"] = { fg = c.overlay2 },
    ["@tag"] = { fg = c.subtext1 },
    ["@tag.attribute"] = { fg = c.overlay2 },
    ["@tag.builtin"] = { link = "@tag" },
    ["@tag.delimiter"] = { link = "@tag" },
    ["@type"] = { link = "Type" },
    ["@type.builtin"] = { fg = c.subtext1 },
    ["@type.definition"] = { fg = c.text },
    ["@type.qualifier"] = { link = "@keyword" },
    ["@variable"] = { fg = c.text },
    ["@variable.builtin"] = { fg = c.overlay1 },
    ["@variable.member"] = { fg = c.subtext1 },
    ["@variable.parameter"] = { fg = c.subtext0 },
    ["@variable.parameter.builtin"] = { link = "@variable.builtin" },

    -- LSP semantic tokens (following monoglow/groups/semantics_token.lua)
    ["@lsp.type.boolean"] = { link = "@boolean" },
    ["@lsp.type.builtinType"] = { link = "@type.builtin" },
    ["@lsp.type.comment"] = {}, -- defer to Treesitter so comment injections (@comment.todo, etc.) aren't overwritten
    ["@lsp.type.decorator"] = { link = "@attribute" },
    ["@lsp.type.deriveHelper"] = { link = "@attribute" },
    ["@lsp.type.enum"] = { link = "@type" },
    ["@lsp.type.enumMember"] = { link = "@constant" },
    ["@lsp.type.escapeSequence"] = { link = "@string.escape" },
    ["@lsp.type.formatSpecifier"] = { link = "@markup.list" },
    ["@lsp.type.generic"] = { link = "@variable" },
    ["@lsp.type.keyword"] = { link = "@keyword" },
    ["@lsp.type.lifetime"] = { link = "@keyword.storage" },
    ["@lsp.type.namespace"] = { link = "@module" },
    ["@lsp.type.namespace.python"] = { link = "@variable" },
    ["@lsp.type.number"] = { link = "@number" },
    ["@lsp.type.operator"] = { link = "@operator" },
    ["@lsp.type.parameter"] = { link = "@variable.parameter" },
    ["@lsp.type.property"] = { link = "@property" },
    ["@lsp.type.selfKeyword"] = { link = "@variable.builtin" },
    ["@lsp.type.selfTypeKeyword"] = { link = "@variable.builtin" },
    ["@lsp.type.string"] = { link = "@string" },
    ["@lsp.type.typeAlias"] = { link = "@type.definition" },
    ["@lsp.type.unresolvedReference"] = { sp = c.red, undercurl = true },

    ["@lsp.typemod.class.defaultLibrary"] = { link = "@type.builtin" },
    ["@lsp.typemod.enum.defaultLibrary"] = { link = "@type.builtin" },
    ["@lsp.typemod.enumMember.defaultLibrary"] = { link = "@constant.builtin" },
    ["@lsp.typemod.function.defaultLibrary"] = { link = "@function.builtin" },
    ["@lsp.typemod.keyword.async"] = { link = "@keyword.coroutine" },
    ["@lsp.typemod.keyword.injected"] = { link = "@keyword" },
    ["@lsp.typemod.macro.defaultLibrary"] = { link = "@function.builtin" },
    ["@lsp.typemod.method.defaultLibrary"] = { link = "@function.builtin" },
    ["@lsp.typemod.operator.injected"] = { link = "@operator" },
    ["@lsp.typemod.string.injected"] = { link = "@string" },
    ["@lsp.typemod.struct.defaultLibrary"] = { link = "@type.builtin" },
    ["@lsp.typemod.variable.callable"] = { link = "@function" },
    ["@lsp.typemod.variable.defaultLibrary"] = { link = "@variable.builtin" },
    ["@lsp.typemod.variable.injected"] = { link = "@variable" },
    ["@lsp.typemod.variable.static"] = { link = "@constant" },
  }

  local mode_keys = { "blue", "green", "mauve", "red", "peach" }
  for _, key in ipairs(mode_keys) do
    highlights["StatuslineA_" .. key] =
      { fg = c.mantle, bg = glow, bold = true }
    highlights["StatuslineZ_" .. key] =
      { fg = c.mantle, bg = glow, bold = true }
    highlights["StatuslineB_" .. key] = { fg = glow, bg = c.surface0 }
    highlights["StatuslineSepAB_" .. key] = { fg = glow, bg = c.surface0 }
    highlights["StatuslineSepYZ_" .. key] = { fg = glow, bg = c.surface0 }
    highlights["StatuslineSepAC_" .. key] = { fg = glow, bg = c.mantle }
  end

  return highlights
end

function M.load()
  vim.cmd.highlight("clear")
  if vim.fn.exists("syntax_on") == 1 then
    vim.cmd.syntax("reset")
  end

  vim.o.termguicolors = true
  vim.g.colors_name = "catppuccin-mono"

  for group in pairs(vim.api.nvim_get_hl(0, {})) do
    vim.api.nvim_set_hl(0, group, {})
  end

  local is_light = vim.o.background == "light"
  local palette = is_light and palettes.latte or palettes.macchiato

  set_terminal_colors(palette, is_light)

  for group, opts in pairs(build(palette)) do
    vim.api.nvim_set_hl(0, group, opts)
  end
end

return M
