local api = vim.api
local fn = vim.fn

local config = require("luafx.config")
local fs = require("luafx.fs")
local jobs = require("luafx.jobs")
local Tree = require("luafx.tree")

local M = {}

local ns_id = api.nvim_create_namespace("luafx_render")

---@type table<integer, LuafxView>
local views_by_buf = {}
---@type table<string, LuafxView>
local views_by_name = {}

local has_devicons, devicons = pcall(require, "nvim-web-devicons")

---@class LuafxView
---@field name string
---@field bufnr integer
---@field prev_win? integer
---@field prev_buf? integer
---@field split string
---@field direction string
---@field winwidth integer
---@field winheight integer
---@field listed boolean
---@field columns string[]
---@field default_columns string[]
---@field tree LuafxTree
---@field last_action? { name: string, arg: any }
---@field cursor_history table<string, string>
local View = {}
View.__index = View

---@param bufnr? integer
---@return LuafxView?
function M.get_by_buf(bufnr)
  bufnr = bufnr or api.nvim_get_current_buf()
  return views_by_buf[bufnr]
end

---@param name string
---@return LuafxView?
function M.get_by_name(name)
  return views_by_name[name]
end

---@return LuafxView[]
function M.list_views()
  local out = {}
  for bufnr, view in pairs(views_by_buf) do
    if api.nvim_buf_is_valid(bufnr) then
      out[#out + 1] = view
    else
      views_by_buf[bufnr] = nil
      if views_by_name[view.name] == view then
        views_by_name[view.name] = nil
      end
    end
  end
  return out
end

function M.refresh_all()
  for _, view in ipairs(M.list_views()) do
    local cur_item = view:get_current_item()
    local keep_path = cur_item and cur_item.path or nil
    view:clear_dir_size_cache()
    view.tree:refresh()
    view:render(keep_path)
  end
end

--- Re-render all open views without rescanning disk (e.g. for async job progress badges).
function M.render_all()
  for _, view in ipairs(M.list_views()) do
    local cur_item = view:get_current_item()
    local keep_path = cur_item and cur_item.path or nil
    view:render(keep_path)
  end
end

local MAX_DIR_SIZE_JOBS = 4

---@return boolean
function View:has_size_column()
  for _, c in ipairs(self.columns) do
    if c == "size" then
      return true
    end
  end
  return false
end

function View:cancel_dir_size_jobs()
  if self._dir_size_timer then
    pcall(function()
      self._dir_size_timer:stop()
      self._dir_size_timer:close()
    end)
    self._dir_size_timer = nil
  end
  for obj in pairs(self._dir_size_active) do
    pcall(obj.kill, obj, 15)
  end
  self._dir_size_active = {}
  self._dir_size_queue = {}
  self._dir_size_pending = {}
  self._dir_size_running = 0
  self._dir_size_gen = (self._dir_size_gen or 0) + 1
  self._symlink_gen = (self._symlink_gen or 0) + 1
  self._symlink_pending = {}
end

---@return boolean
function View:needs_stat()
  for _, c in ipairs(self.columns or {}) do
    if c == "size" or c == "time" then
      return true
    end
  end
  return self.tree and (self.tree.sort == "size" or self.tree.sort == "time") or false
end

function View:_hydrate_symlinks_async()
  local gen = self._symlink_gen or 0
  self._symlink_pending = self._symlink_pending or {}
  for _, item in ipairs(self.tree.items) do
    if item.is_symlink and item.stat_loaded == false and not self._symlink_pending[item.path] then
      local p = item.path
      self._symlink_pending[p] = true
      vim.uv.fs_stat(p, function(err, st)
        vim.schedule(function()
          if (self._symlink_gen or 0) ~= gen or not api.nvim_buf_is_valid(self.bufnr) then
            return
          end
          self._symlink_pending[p] = nil
          local changed = false
          for _, node in ipairs(self.tree.items) do
            if node.path == p then
              local is_dir = (not err and st ~= nil and st.type == "directory")
              local is_broken = (err ~= nil or st == nil)
              if node.is_dir ~= is_dir or node.is_broken_symlink ~= is_broken then
                changed = true
              end
              node.is_dir = is_dir
              node.is_broken_symlink = is_broken
              node.stat_loaded = true
              if is_dir then
                node.file_type = "dir"
              end
            end
          end
          if changed then
            self:_schedule_dir_size_redraw()
          end
        end)
      end)
    end
  end
end

function View:clear_dir_size_cache()
  self:cancel_dir_size_jobs()
  self.tree.dir_sizes = {}
end

function View:_schedule_dir_size_redraw()
  if self._dir_size_timer then
    return
  end
  local timer = vim.uv.new_timer()
  self._dir_size_timer = timer
  timer:start(40, 0, vim.schedule_wrap(function()
    if self._dir_size_timer == timer then
      self._dir_size_timer = nil
    end
    pcall(function()
      timer:stop()
      timer:close()
    end)
    if not api.nvim_buf_is_valid(self.bufnr) then
      return
    end
    local cur = self:get_current_item()
    local keep_path = cur and cur.path or nil
    if self.tree.sort == "size" then
      self.tree:refresh()
    end
    self:render(keep_path)
  end))
end

function View:_pump_dir_size_queue()
  local gen = self._dir_size_gen
  while self._dir_size_running < MAX_DIR_SIZE_JOBS and #self._dir_size_queue > 0 do
    local dir_path = table.remove(self._dir_size_queue, 1)
    self._dir_size_running = self._dir_size_running + 1
    local obj
    obj = fs.dir_size_async(dir_path, function(bytes)
      if obj then
        self._dir_size_active[obj] = nil
      end
      if self._dir_size_gen ~= gen then
        return
      end
      self._dir_size_running = math.max(0, self._dir_size_running - 1)
      self._dir_size_pending[dir_path] = nil
      if bytes ~= nil then
        self.tree.dir_sizes[dir_path] = bytes
        for _, item in ipairs(self.tree.items) do
          if item.path == dir_path then
            item.size = bytes
          end
        end
        self:_schedule_dir_size_redraw()
      else
        -- 計算不能なディレクトリを再試行し続けないよう -1 を記録
        self.tree.dir_sizes[dir_path] = -1
      end
      self:_pump_dir_size_queue()
    end)
    if obj then
      self._dir_size_active[obj] = true
    end
  end
end

function View:ensure_dir_sizes()
  if config.values.dir_size ~= "async" then
    return
  end
  if not self:has_size_column() and self.tree.sort ~= "size" then
    return
  end
  for _, item in ipairs(self.tree.items) do
    if item.is_dir and not item.is_root then
      local p = item.path
      if self.tree.dir_sizes[p] == nil and not self._dir_size_pending[p] then
        self._dir_size_pending[p] = true
        self._dir_size_queue[#self._dir_size_queue + 1] = p
      end
    end
  end
  self:_pump_dir_size_queue()
end

---@return integer
function View:get_cursor_row()
  local win = fn.bufwinid(self.bufnr)
  if win ~= -1 and api.nvim_win_is_valid(win) then
    return api.nvim_win_get_cursor(win)[1]
  end
  return 1
end

---@return LuafxNode?
function View:get_current_item()
  return self.tree:get_item(self:get_cursor_row())
end

---@param row integer
function View:set_cursor_row(row)
  local win = fn.bufwinid(self.bufnr)
  if win == -1 or not api.nvim_win_is_valid(win) then
    return
  end
  local count = #self.tree.items
  if count == 0 then
    return
  end
  local clamped = math.max(1, math.min(row, count))
  pcall(api.nvim_win_set_cursor, win, { clamped, 0 })
end

---@param str string
---@param target_width integer
---@return string
local function pad_right(str, target_width)
  local w = fn.strdisplaywidth(str)
  if w >= target_width then
    return str
  end
  return str .. string.rep(" ", target_width - w)
end

---@param str string
---@param max_width integer
---@return string
local function truncate_display(str, max_width)
  if max_width <= 0 or fn.strdisplaywidth(str) <= max_width then
    return str
  end
  local chars = fn.split(str, "\\zs")
  local acc = ""
  local width = 0
  for _, ch in ipairs(chars) do
    local cw = fn.strdisplaywidth(ch)
    if width + cw + 1 > max_width then
      return acc .. "…"
    end
    acc = acc .. ch
    width = width + cw
  end
  return acc
end

---@param item LuafxNode
---@param cfg LuafxConfig
---@param show_symlink_target boolean
---@return string, string
local function format_filename(item, cfg, show_symlink_target)
  local text
  local hl
  if item.is_root then
    local root_display = item.path
    if root_display:sub(-1) ~= "/" then
      root_display = root_display .. "/"
    end
    text = root_display
    hl = "LuafxRoot"
  elseif item.is_symlink and show_symlink_target then
    local suffix = item.is_dir and "/" or ""
    if item.symlink_target then
      text = item.name .. suffix .. " -> " .. item.symlink_target
    else
      text = item.name .. suffix
    end
    hl = item.is_broken_symlink and "LuafxBrokenSymlink" or "LuafxSymlink"
  elseif item.is_symlink and item.is_broken_symlink then
    text = item.name
    hl = "LuafxBrokenSymlink"
  elseif item.is_dir then
    text = item.name .. "/"
    hl = "LuafxDirectory"
  elseif item.is_executable then
    text = item.name
    hl = "LuafxExecutable"
  else
    text = item.name
    hl = "LuafxFilename"
  end

  if item.selected then
    hl = "LuafxSelected"
  end

  local fcfg = cfg.column_config.filename or {}
  if fcfg.max_width and fcfg.max_width > 0 then
    text = truncate_display(text, fcfg.max_width)
  end
  return text, hl
end

---@param item LuafxNode
---@param cfg LuafxConfig
---@return string, string?
local function format_icon(item, cfg)
  local icfg = cfg.column_config.icon or {}
  if item.is_root then
    return icfg.root_icon or " ", "LuafxRoot"
  end
  if item.is_dir then
    local ch = item.opened and (icfg.opened_icon or "▾") or (icfg.directory_icon or "▸")
    return ch, "LuafxDirectory"
  end
  if icfg.use_devicons ~= false and has_devicons then
    local ext = item.name:match(".+%.([^.]+)$") or ""
    local icon, icon_hl = devicons.get_icon(item.name, ext, { default = true })
    if icon and icon ~= "" then
      return icon, icon_hl
    end
  end
  return icfg.default_icon or " ", nil
end

---@param preserve_path? string
function View:render(preserve_path)
  if not api.nvim_buf_is_valid(self.bufnr) then
    return
  end

  local cfg = config.values
  local cols = self.columns
  local items = self.tree.items

  -- filename 列より後ろにカラムがある場合は幅を揃える
  local has_trailing = false
  for i, c in ipairs(cols) do
    if c == "filename" and i < #cols then
      has_trailing = true
      break
    end
  end

  local fname_width = 0
  local pre_fnames = {}
  local show_link = self.show_symlink_target == true
  if has_trailing then
    local fcfg = cfg.column_config.filename or {}
    local min_w = fcfg.min_width or 40
    local max_w = fcfg.max_width or 300
    for idx, item in ipairs(items) do
      local text, hl = format_filename(item, cfg, show_link)
      pre_fnames[idx] = { text, hl }
      local w = fn.strdisplaywidth(text)
      if w > fname_width then
        fname_width = w
      end
    end
    fname_width = math.max(min_w, math.min(fname_width, max_w))
  end

  local lines = {}
  local highlights = {} -- { row0, col_start, col_end, hl_group }

  for idx, item in ipairs(items) do
    local parts = {}
    local col_byte = 0

    local function push(text, hl_group)
      if text == "" then
        return
      end
      local len = #text
      if hl_group then
        highlights[#highlights + 1] = { idx - 1, col_byte, col_byte + len, hl_group }
      end
      parts[#parts + 1] = text
      col_byte = col_byte + len
    end

    for ci, col_name in ipairs(cols) do
      if ci > 1 and col_name ~= "indent" then
        push(" ", nil)
      end

      if col_name == "mark" then
        local mcfg = cfg.column_config.mark or {}
        if item.is_root then
          push(mcfg.root_icon or " ", nil)
        elseif item.selected then
          push(mcfg.selected_icon or "*", "LuafxMark")
        elseif item.is_readonly then
          push(mcfg.readonly_icon or "x", "LuafxReadonly")
        else
          push(" ", nil)
        end
      elseif col_name == "indent" then
        local icfg = cfg.column_config.indent or {}
        local unit = icfg.indent or "  "
        local depth = math.max(0, (item.level or 1) - 1)
        if depth > 0 then
          push(string.rep(unit, depth), "LuafxIndent")
        end
      elseif col_name == "icon" then
        local icon, icon_hl = format_icon(item, cfg)
        push(icon, icon_hl)
      elseif col_name == "filename" then
        local text, hl
        if pre_fnames[idx] then
          text, hl = pre_fnames[idx][1], pre_fnames[idx][2]
        else
          text, hl = format_filename(item, cfg, show_link)
        end
        if has_trailing then
          push(pad_right(text, fname_width), hl)
        else
          push(text, hl)
        end
      elseif col_name == "type" then
        local t = item.is_dir and "dir" or (item.is_symlink and "link" or fn.fnamemodify(item.name, ":e"))
        if t == "" then
          t = "file"
        end
        push(pad_right(t, 6), "LuafxType")
      elseif col_name == "size" then
        if item.is_root then
          push("      ", "LuafxSize")
        elseif item.is_dir then
          local ds = self.tree.dir_sizes[item.path]
          if ds ~= nil and ds >= 0 then
            push(fs.format_size(ds), "LuafxSize")
          elseif config.values.dir_size == "async" and ds == nil then
            push("   ...", "LuafxTime")
          else
            push("      ", "LuafxSize")
          end
        else
          push(fs.format_size(item.size), "LuafxSize")
        end
      elseif col_name == "time" then
        local tcfg = cfg.column_config.time or {}
        local ts = fs.format_time(item.mtime, tcfg.format)
        push(ts, "LuafxTime")
      end
    end

    -- ルート行の末尾に現在の並び順インジケータ・非同期ジョブ進捗を表示
    if item.is_root then
      if self.tree.sort ~= "filename" or self.tree.sort_order ~= "asc" then
        local arrow = self.tree.sort_order == "desc" and "↓" or "↑"
        push(string.format("  [%s %s]", self.tree.sort, arrow), "LuafxSortBadge")
      end
      local jst = jobs.status()
      if jst then
        local verb = jst.mode == "copy" and "copying"
          or jst.mode == "move" and "moving"
          or jst.mode == "trash" and "trashing"
          or "deleting"
        local suffix = jst.queued > 0 and string.format(" +%d", jst.queued) or ""
        push(string.format("  [%s %d/%d%s]", verb, jst.done, jst.total, suffix), "LuafxJobBadge")
      end
    end

    lines[idx] = table.concat(parts)
  end

  local was_mod = vim.bo[self.bufnr].modifiable
  vim.bo[self.bufnr].modifiable = true
  api.nvim_buf_set_lines(self.bufnr, 0, -1, false, lines)
  vim.bo[self.bufnr].modifiable = false
  if was_mod then
    -- luafx バッファは常に読み取り専用を保つ
    vim.bo[self.bufnr].modifiable = false
  end

  api.nvim_buf_clear_namespace(self.bufnr, ns_id, 0, -1)
  for _, h in ipairs(highlights) do
    pcall(api.nvim_buf_set_extmark, self.bufnr, ns_id, h[1], h[2], {
      end_col = h[3],
      hl_group = h[4],
    })
  end

  if preserve_path then
    local row = self.tree:find_row(preserve_path)
    if row then
      self:set_cursor_row(row)
      self:ensure_dir_sizes()
      self:_hydrate_symlinks_async()
      return
    end
  end
  local cur = self:get_cursor_row()
  if cur > #items then
    self:set_cursor_row(#items)
  end
  self:ensure_dir_sizes()
  self:_hydrate_symlinks_async()
end

---@param view LuafxView
---@param opts table
local function apply_window_options(view, opts)
  local win = api.nvim_get_current_win()
  local wo = vim.wo[win][0]
  wo.cursorline = true
  wo.wrap = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.spell = false
  if view.split == "vertical" and opts.winwidth and opts.winwidth > 0 then
    pcall(api.nvim_win_set_width, win, opts.winwidth)
  elseif view.split == "horizontal" and opts.winheight and opts.winheight > 0 then
    pcall(api.nvim_win_set_height, win, opts.winheight)
  end
end

local SAVED_WIN_OPTS = {
  "cursorline",
  "wrap",
  "number",
  "relativenumber",
  "signcolumn",
  "foldcolumn",
  "spell",
}

---@param win integer
---@return table<string, any>
local function capture_win_opts(win)
  local saved = {}
  if api.nvim_win_is_valid(win) then
    for _, opt in ipairs(SAVED_WIN_OPTS) do
      saved[opt] = vim.wo[win][opt]
    end
  end
  return saved
end

---@param win integer
---@param saved? table<string, any>
function M.restore_win_opts(win, saved)
  if not saved or not api.nvim_win_is_valid(win) then
    return
  end
  for _, opt in ipairs(SAVED_WIN_OPTS) do
    if saved[opt] ~= nil then
      pcall(function()
        vim.wo[win][0][opt] = saved[opt]
      end)
    end
  end
end

---@param view LuafxView
---@param opts table
local function open_window_for_view(view, opts)
  -- 現在のタブに既に表示中ならそのウィンドウへフォーカス
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if api.nvim_win_get_buf(w) == view.bufnr then
      api.nvim_set_current_win(w)
      apply_window_options(view, opts)
      return
    end
  end

  local cur_win = api.nvim_get_current_win()
  local cur_buf = api.nvim_get_current_buf()
  if not views_by_buf[cur_buf] then
    view.prev_win = cur_win
    view.prev_buf = cur_buf
    if vim.bo[cur_buf].buftype == "" then
      view.prev_win_opts = capture_win_opts(cur_win)
    end
  end

  local split = opts.split or view.split or "no"
  local dir = opts.direction or view.direction or "topleft"
  view.split = split
  view.direction = dir

  if split == "vertical" then
    local size = opts.winwidth or view.winwidth or 35
    vim.cmd(string.format("%s %dvsplit", dir, size))
    api.nvim_win_set_buf(0, view.bufnr)
  elseif split == "horizontal" then
    local size = opts.winheight or view.winheight or 20
    vim.cmd(string.format("%s %dsplit", dir, size))
    api.nvim_win_set_buf(0, view.bufnr)
  elseif split == "floating" then
    local width = math.min(opts.winwidth or 90, math.max(20, vim.o.columns - 6))
    local height = math.min(opts.winheight or 30, math.max(10, vim.o.lines - 6))
    api.nvim_open_win(view.bufnr, true, {
      relative = "editor",
      row = math.floor((vim.o.lines - height) / 2),
      col = math.floor((vim.o.columns - width) / 2),
      width = width,
      height = height,
      border = "rounded",
      style = "minimal",
    })
  else
    api.nvim_win_set_buf(0, view.bufnr)
  end

  apply_window_options(view, opts)
end

---@param bufnr integer
local function apply_default_keymaps(bufnr)
  local kms = config.values.keymaps
  if type(kms) ~= "table" then
    return
  end
  for lhs, spec in pairs(kms) do
    local mode = "n"
    local rhs = spec
    local extra = { buffer = bufnr, silent = true, nowait = true }
    if type(spec) == "table" then
      rhs = spec[1]
      mode = spec.mode or "n"
      if spec.desc then
        extra.desc = spec.desc
      end
      if spec.expr ~= nil then
        extra.expr = spec.expr
      end
      if spec.nowait ~= nil then
        extra.nowait = spec.nowait
      end
    end
    if rhs then
      vim.keymap.set(mode, lhs, rhs, extra)
    end
  end
end

---@param opts? table
---@return LuafxView
function M.open(opts)
  opts = opts or {}
  local cfg = config.values
  config.setup_highlights()

  local name = opts.buffer_name or cfg.buffer_name or ("tab" .. api.nvim_get_current_tabpage())
  local resume = opts.resume ~= false
  local split = opts.split or cfg.split or "no"
  local direction = opts.direction or cfg.direction or "topleft"
  local winwidth = opts.winwidth or cfg.winwidth or 90
  local winheight = opts.winheight or cfg.winheight or 30
  local listed = opts.listed
  if listed == nil then
    listed = cfg.listed == true
  end

  local existing = resume and views_by_name[name] or nil
  if existing and api.nvim_buf_is_valid(existing.bufnr) then
    if opts.columns then
      existing.columns = config.parse_columns(opts.columns)
      existing.default_columns = vim.deepcopy(existing.columns)
    end
    existing.tree.fast_stat = not existing:needs_stat()
    if opts.sort then
      existing.tree:set_sort(opts.sort, opts.sort_order)
    elseif opts.sort_order and opts.sort_order ~= existing.tree.sort_order then
      existing.tree:set_sort(existing.tree.sort, opts.sort_order)
    end
    vim.bo[existing.bufnr].buflisted = listed
    if opts.path and opts.path ~= "" then
      existing.tree:cd(opts.path)
    else
      existing.tree:refresh()
    end
    open_window_for_view(existing, {
      split = split,
      direction = direction,
      winwidth = winwidth,
      winheight = winheight,
    })
    local cur_item = existing:get_current_item()
    existing:render(cur_item and cur_item.path or nil)
    return existing
  end

  local root = fs.normalize(opts.path or fn.getcwd() or vim.uv.cwd() or ".")
  local cols = config.parse_columns(opts.columns or cfg.columns)
  local show_ignored = opts.show_ignored_files
  if show_ignored == nil then
    show_ignored = cfg.show_ignored_files == true
  end

  local bufnr = api.nvim_create_buf(listed, true)
  vim.bo[bufnr].buftype = "nofile"
  vim.bo[bufnr].bufhidden = "hide"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].buflisted = listed
  pcall(api.nvim_buf_set_name, bufnr, "[luafx]-" .. name)

  local show_symlink_target = opts.show_symlink_target
  if show_symlink_target == nil then
    show_symlink_target = cfg.show_symlink_target == true
  end

  local cols_need_stat = false
  for _, c in ipairs(cols) do
    if c == "size" or c == "time" then
      cols_need_stat = true
      break
    end
  end
  local init_sort = opts.sort or cfg.sort
  local fast_stat = (not cols_need_stat) and (init_sort ~= "size") and (init_sort ~= "time")

  local view = setmetatable({
    name = name,
    bufnr = bufnr,
    prev_win = nil,
    prev_buf = nil,
    split = split,
    direction = direction,
    winwidth = winwidth,
    winheight = winheight,
    listed = listed,
    columns = cols,
    default_columns = vim.deepcopy(cols),
    show_symlink_target = show_symlink_target,
    tree = Tree.new(root, {
      show_ignored = show_ignored,
      ignored_patterns = cfg.ignored_patterns,
      sort = init_sort,
      sort_order = opts.sort_order or cfg.sort_order,
      sort_dirs_first = opts.sort_dirs_first ~= nil and opts.sort_dirs_first or cfg.sort_dirs_first,
      fast_stat = fast_stat,
    }),
    last_action = nil,
    cursor_history = {},
    _dir_size_queue = {},
    _dir_size_pending = {},
    _dir_size_active = {},
    _dir_size_running = 0,
    _dir_size_gen = 0,
    _dir_size_timer = nil,
    _symlink_gen = 0,
    _symlink_pending = {},
  }, View)

  views_by_buf[bufnr] = view
  views_by_name[name] = view

  api.nvim_create_autocmd("BufWipeout", {
    buffer = bufnr,
    once = true,
    callback = function()
      view:cancel_dir_size_jobs()
      views_by_buf[bufnr] = nil
      if views_by_name[name] == view then
        views_by_name[name] = nil
      end
    end,
  })

  open_window_for_view(view, {
    split = split,
    direction = direction,
    winwidth = winwidth,
    winheight = winheight,
  })

  -- FileType イベント発火でユーザーの autocmd FileType luafx を実行
  vim.bo[bufnr].filetype = "luafx"
  apply_default_keymaps(bufnr)

  view:render()
  -- 初期カーソルは子要素があれば 2 行目 (先頭ファイル/ディレクトリ) に置く
  if #view.tree.items >= 2 then
    view:set_cursor_row(2)
  end

  return view
end

return M
