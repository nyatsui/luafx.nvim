local M = {}

---@class LuafxColumnConfig
---@field filename { min_width: integer, max_width: integer }
---@field mark { selected_icon: string, readonly_icon: string, root_icon: string }
---@field indent { indent: string }
---@field icon { directory_icon: string, opened_icon: string, root_icon: string, default_icon: string, use_devicons: boolean }
---@field time { format: string }

---@class LuafxConfig
---@field columns string[]
---@field toggle_columns string[]
---@field show_ignored_files boolean
---@field ignored_patterns string[]
---@field split "no"|"vertical"|"horizontal"|"floating"
---@field direction "topleft"|"botright"|"aboveleft"|"belowright"
---@field winwidth integer
---@field winheight integer
---@field listed boolean
---@field resume boolean
---@field buffer_name string
---@field trash_command string[]|fun(path: string): boolean, string?
---@field column_config LuafxColumnConfig
---@field keymaps table<string, any>

M.defaults = {
  columns = { "mark", "indent", "icon", "filename" },
  toggle_columns = { "mark", "indent", "icon", "filename", "type", "size", "time" },
  show_ignored_files = false,
  show_symlink_target = false,
  dir_size = "async", -- "async" (size列表示時に非同期計算) | "off"
  async_paste = true, -- true: バックグラウンド非同期コピー/移動 (false: 同期)
  ignored_patterns = { "^%." },
  sort = "filename", -- "filename" | "type" | "size" | "time"
  sort_order = "asc", -- "asc" | "desc"
  sort_dirs_first = true,
  split = "no",
  direction = "topleft",
  winwidth = 90,
  winheight = 30,
  listed = false,
  resume = true,
  buffer_name = nil, -- nil の場合はタブ ID ごとに独立インスタンス ("tab<id>")
  trash_command = nil,
  column_config = {
    filename = {
      min_width = 40,
      max_width = 300,
    },
    mark = {
      selected_icon = "*",
      readonly_icon = "x",
      root_icon = " ",
    },
    indent = {
      indent = "  ",
    },
    icon = {
      directory_icon = "▸",
      opened_icon = "▾",
      root_icon = " ",
      default_icon = " ",
      use_devicons = true,
    },
    time = {
      format = "%Y.%m.%d %H:%M",
    },
  },
  keymaps = nil,
}

---@type LuafxConfig
M.values = vim.deepcopy(M.defaults)

---@param opts? table
function M.setup(opts)
  M.values = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  M.setup_highlights()
end

function M.setup_highlights()
  local hl = vim.api.nvim_set_hl
  hl(0, "LuafxRoot", { link = "Identifier", default = true })
  hl(0, "LuafxDirectory", { link = "Directory", default = true })
  hl(0, "LuafxFilename", { link = "Normal", default = true })
  hl(0, "LuafxExecutable", { link = "Normal", default = true })
  hl(0, "LuafxSymlink", { link = "Special", default = true })
  hl(0, "LuafxBrokenSymlink", { link = "ErrorMsg", default = true })
  hl(0, "LuafxSelected", { link = "Statement", default = true })
  hl(0, "LuafxMark", { link = "Constant", default = true })
  hl(0, "LuafxReadonly", { link = "WarningMsg", default = true })
  hl(0, "LuafxIndent", { link = "Comment", default = true })
  hl(0, "LuafxType", { link = "Type", default = true })
  hl(0, "LuafxSize", { link = "Number", default = true })
  hl(0, "LuafxTime", { link = "Comment", default = true })
  hl(0, "LuafxSortBadge", { link = "Special", default = true })
  hl(0, "LuafxJobBadge", { link = "WarningMsg", default = true })
  hl(0, "LuafxCursorLine", { link = "CursorLine", default = true })
end

---@param cols string|string[]|nil
---@return string[]
function M.parse_columns(cols)
  if type(cols) == "table" then
    return vim.deepcopy(cols)
  end
  if type(cols) == "string" and cols ~= "" then
    return vim.split(cols, ":", { trimempty = true })
  end
  return vim.deepcopy(M.values.columns)
end

return M
