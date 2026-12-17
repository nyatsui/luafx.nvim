local fs = require("luafx.fs")

---@class LuafxNode
---@field name string
---@field path string
---@field is_root boolean
---@field is_dir boolean
---@field is_symlink boolean
---@field is_broken_symlink boolean
---@field symlink_target? string
---@field is_executable boolean
---@field is_readonly boolean
---@field size integer
---@field mtime integer
---@field file_type string
---@field level integer
---@field opened boolean
---@field selected boolean

---@class LuafxTree
---@field root string
---@field show_ignored boolean
---@field ignored_patterns string[]
---@field sort string
---@field sort_order "asc"|"desc"
---@field sort_dirs_first boolean
---@field expanded table<string, boolean>
---@field selected table<string, boolean>
---@field items LuafxNode[]
local Tree = {}
Tree.__index = Tree

local VALID_SORT = {
  filename = true,
  type = true,
  size = true,
  time = true,
}

---@param by? string
---@param order? string
---@return string, "asc"|"desc"
local function parse_sort_spec(by, order)
  local col = by or "filename"
  local dir = order
  if type(col) == "string" then
    if col:sub(1, 1) == "-" then
      col = col:sub(2)
      dir = dir or "desc"
    elseif col:sub(1, 1) == "+" then
      col = col:sub(2)
      dir = dir or "asc"
    end
  end
  if not VALID_SORT[col] then
    col = "filename"
  end
  if dir ~= "asc" and dir ~= "desc" then
    dir = (col == "size" or col == "time") and "desc" or "asc"
  end
  return col, dir
end

---@param root string
---@param opts? { show_ignored?: boolean, ignored_patterns?: string[], sort?: string, sort_order?: "asc"|"desc", sort_dirs_first?: boolean, fast_stat?: boolean }
---@return LuafxTree
function Tree.new(root, opts)
  opts = opts or {}
  local sort_by, sort_order = parse_sort_spec(opts.sort or "filename", opts.sort_order or "asc")
  local self = setmetatable({
    root = fs.normalize(root),
    show_ignored = opts.show_ignored == true,
    ignored_patterns = opts.ignored_patterns or { "^%." },
    sort = sort_by,
    sort_order = sort_order,
    sort_dirs_first = opts.sort_dirs_first ~= false,
    fast_stat = opts.fast_stat == true,
    dir_sizes = opts.dir_sizes or {},
    expanded = {},
    selected = {},
    items = {},
  }, Tree)
  self:refresh()
  return self
end

---@param dir string
---@param level integer
---@param out LuafxNode[]
---@param valid_paths table<string, boolean>
function Tree:_collect(dir, level, out, valid_paths)
  local use_fast = (self.fast_stat == true) and (self.sort ~= "size") and (self.sort ~= "time")
  local entries = fs.scandir(dir, {
    show_ignored = self.show_ignored,
    ignored_patterns = self.ignored_patterns,
    sort = self.sort,
    sort_order = self.sort_order,
    sort_dirs_first = self.sort_dirs_first,
    dir_sizes = self.dir_sizes,
    fast = use_fast,
  })
  for _, entry in ipairs(entries) do
    local is_opened = entry.is_dir and (self.expanded[entry.path] == true)
    valid_paths[entry.path] = true
    out[#out + 1] = {
      name = entry.name,
      path = entry.path,
      is_root = false,
      is_dir = entry.is_dir,
      is_symlink = entry.is_symlink,
      is_broken_symlink = entry.is_broken_symlink,
      symlink_target = entry.symlink_target,
      is_executable = entry.is_executable,
      is_readonly = entry.is_readonly,
      size = entry.size,
      mtime = entry.mtime,
      file_type = entry.file_type,
      stat_loaded = entry.stat_loaded ~= false,
      level = level,
      opened = is_opened,
      selected = self.selected[entry.path] == true,
    }
    if is_opened then
      self:_collect(entry.path, level + 1, out, valid_paths)
    end
  end
end

function Tree:refresh()
  local use_fast = (self.fast_stat == true) and (self.sort ~= "size") and (self.sort ~= "time")
  local root_stat = (not use_fast) and vim.uv.fs_stat(self.root) or nil
  local items = {
    {
      name = self.root,
      path = self.root,
      is_root = true,
      is_dir = true,
      is_symlink = false,
      is_broken_symlink = false,
      symlink_target = nil,
      is_executable = false,
      is_readonly = false,
      size = root_stat and root_stat.size or 0,
      mtime = (root_stat and root_stat.mtime and root_stat.mtime.sec) or 0,
      file_type = "dir",
      level = 0,
      opened = true,
      selected = false,
    },
  }
  local valid_paths = { [self.root] = true }
  self:_collect(self.root, 1, items, valid_paths)

  -- 存在しなくなったパスを選択・展開状態から掃除
  for p in pairs(self.selected) do
    if not valid_paths[p] then
      self.selected[p] = nil
    end
  end
  for p in pairs(self.expanded) do
    if not valid_paths[p] then
      self.expanded[p] = nil
    end
  end

  self.items = items
end

---@param target_dir string
function Tree:cd(target_dir)
  local norm = fs.normalize(target_dir)
  if not fs.is_dir(norm) then
    return false, "Not a directory: " .. norm
  end
  self.root = norm
  self.expanded = {}
  self.selected = {}
  self:refresh()
  return true, nil
end

---@param path string
---@return boolean
function Tree:toggle_expand(path)
  if path == self.root then
    return false
  end
  if not fs.is_dir(path) then
    return false
  end
  if self.expanded[path] then
    self.expanded[path] = nil
  else
    self.expanded[path] = true
  end
  self:refresh()
  return true
end

---@param path string
---@return boolean
function Tree:close_tree(path)
  if self.expanded[path] then
    self.expanded[path] = nil
    self:refresh()
    return true
  end
  return false
end

function Tree:toggle_ignored()
  self.show_ignored = not self.show_ignored
  self:refresh()
end

---@param by string
---@param order? "asc"|"desc"
function Tree:set_sort(by, order)
  local raw_col = by
  local explicit_order = order
  if type(raw_col) == "string" then
    if raw_col:sub(1, 1) == "-" then
      raw_col = raw_col:sub(2)
      explicit_order = explicit_order or "desc"
    elseif raw_col:sub(1, 1) == "+" then
      raw_col = raw_col:sub(2)
      explicit_order = explicit_order or "asc"
    end
  end
  if not VALID_SORT[raw_col] then
    return false
  end

  if not explicit_order and raw_col == self.sort then
    -- 同じカラムを再指定した場合は昇順・降順をトグル
    self.sort_order = self.sort_order == "asc" and "desc" or "asc"
  else
    local col, dir = parse_sort_spec(raw_col, explicit_order)
    self.sort = col
    self.sort_order = dir
  end
  self:refresh()
  return true
end

function Tree:reverse_sort()
  self.sort_order = self.sort_order == "asc" and "desc" or "asc"
  self:refresh()
end

---@param path string
---@return boolean
function Tree:toggle_select(path)
  if not path or path == self.root then
    return false
  end
  if self.selected[path] then
    self.selected[path] = nil
  else
    self.selected[path] = true
  end
  for _, item in ipairs(self.items) do
    if item.path == path then
      item.selected = self.selected[path] == true
      break
    end
  end
  return true
end

---@param row1 integer
---@param row2 integer
function Tree:toggle_select_range(row1, row2)
  local start_row = math.min(row1, row2)
  local end_row = math.max(row1, row2)
  for r = start_row, end_row do
    local item = self.items[r]
    if item and not item.is_root then
      self:toggle_select(item.path)
    end
  end
end

function Tree:toggle_select_all()
  local selectable = 0
  local selected_count = 0
  for _, item in ipairs(self.items) do
    if not item.is_root then
      selectable = selectable + 1
      if item.selected then
        selected_count = selected_count + 1
      end
    end
  end
  local select_all = selected_count < selectable
  self.selected = {}
  for _, item in ipairs(self.items) do
    if not item.is_root then
      if select_all then
        self.selected[item.path] = true
        item.selected = true
      else
        item.selected = false
      end
    end
  end
end

function Tree:clear_selection()
  self.selected = {}
  for _, item in ipairs(self.items) do
    item.selected = false
  end
end

---@param row integer
---@return LuafxNode?
function Tree:get_item(row)
  return self.items[row]
end

---@param cursor_row integer
---@return LuafxNode[]
function Tree:get_targets(cursor_row)
  local targets = {}
  for _, item in ipairs(self.items) do
    if item.selected and not item.is_root then
      targets[#targets + 1] = item
    end
  end
  if #targets > 0 then
    return targets
  end
  local cur = self.items[cursor_row]
  if cur and not cur.is_root then
    return { cur }
  end
  return {}
end

---@param cursor_row integer
---@return string
function Tree:get_target_dir(cursor_row)
  local cur = self.items[cursor_row]
  if not cur or cur.is_root then
    return self.root
  end
  if cur.is_dir and cur.opened then
    return cur.path
  end
  return fs.dirname(cur.path)
end

---@param path string
---@return integer?
function Tree:find_row(path)
  local norm = fs.normalize(path)
  for i, item in ipairs(self.items) do
    if item.path == norm then
      return i
    end
  end
  return nil
end

return Tree
