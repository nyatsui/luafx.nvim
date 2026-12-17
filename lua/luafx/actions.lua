local api = vim.api
local fn = vim.fn

local config = require("luafx.config")
local fs = require("luafx.fs")
local jobs = require("luafx.jobs")
local view_mod = require("luafx.view")

local M = {}

---@type { mode: "copy"|"move"|nil, paths: string[] }
M.clipboard = {
  mode = nil,
  paths = {},
}

-- テストから差し替え可能な入力フック
---@param prompt string
---@param default? string
---@param completion? string
---@return string
M._input = function(prompt, default, completion)
  local ok, val = pcall(function()
    if completion then
      return fn.input(prompt, default or "", completion)
    end
    return fn.input(prompt, default or "")
  end)
  if not ok then
    return ""
  end
  return val or ""
end

-- Enter 不要の 1 キー入力 (テストから差し替え可能)
---@param prompt string
---@return string
M._getchar = function(prompt)
  api.nvim_echo({ { prompt, "Question" } }, false, {})
  vim.cmd("redraw")
  local ok, ch = pcall(fn.getcharstr)
  api.nvim_echo({ { "", "Normal" } }, false, {})
  if not ok or type(ch) ~= "string" then
    return ""
  end
  return ch
end

-- Enter 不要の y/N 確認 (テストから差し替え可能)
---@param prompt string
---@return boolean
M._confirm = function(prompt)
  return M._getchar(prompt):lower() == "y"
end

---@param msg string
---@param level? integer
local function notify(msg, level)
  vim.notify("[luafx] " .. msg, level or vim.log.levels.INFO)
end

---@param view LuafxView
---@return integer?
local function find_edit_window(view)
  if view.prev_win and api.nvim_win_is_valid(view.prev_win) then
    local prev_buf = api.nvim_win_get_buf(view.prev_win)
    if not view_mod.get_by_buf(prev_buf) and api.nvim_win_get_config(view.prev_win).relative == "" then
      return view.prev_win
    end
  end
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    local b = api.nvim_win_get_buf(w)
    if not view_mod.get_by_buf(b) and api.nvim_win_get_config(w).relative == "" then
      return w
    end
  end
  return nil
end

---@param view LuafxView
---@param target_dir string
---@param focus_path? string
local function do_cd(view, target_dir, focus_path)
  local old_root = view.tree.root
  local cur = view:get_current_item()
  if cur then
    view.cursor_history[old_root] = cur.path
  end

  local ok, err = view.tree:cd(target_dir)
  if not ok then
    notify(err or "cd failed", vim.log.levels.ERROR)
    return
  end
  view:cancel_dir_size_jobs()

  local restore = focus_path or view.cursor_history[view.tree.root]
  view:render(restore)
  if not restore or not view.tree:find_row(restore) then
    view:set_cursor_row(#view.tree.items >= 2 and 2 or 1)
  end
end

---@param view LuafxView
---@param path string
---@param open_cmd? string
local function open_file_path(view, path, open_cmd)
  local escaped = fn.fnameescape(path)
  if open_cmd == "vsplit" then
    local target = find_edit_window(view)
    if target and view.split ~= "no" then
      api.nvim_set_current_win(target)
    end
    vim.cmd("vsplit " .. escaped)
    return
  elseif open_cmd == "split" then
    local target = find_edit_window(view)
    if target and view.split ~= "no" then
      api.nvim_set_current_win(target)
    end
    vim.cmd("split " .. escaped)
    return
  elseif open_cmd == "tabedit" then
    vim.cmd("tabedit " .. escaped)
    return
  elseif open_cmd == "pedit" then
    vim.cmd("pedit " .. escaped)
    return
  elseif open_cmd == "drop" then
    -- 開いているウィンドウがあればそこへ移動、なければ編集ウィンドウで開く
    local existing_buf = fn.bufnr(path)
    if existing_buf ~= -1 then
      local existing_win = fn.bufwinid(existing_buf)
      if existing_win ~= -1 and api.nvim_win_is_valid(existing_win) then
        api.nvim_set_current_win(existing_win)
        return
      end
    end
    if view.split ~= "no" then
      local target = find_edit_window(view)
      if target then
        api.nvim_set_current_win(target)
      else
        vim.cmd("rightbelow vsplit")
      end
    else
      view_mod.restore_win_opts(api.nvim_get_current_win(), view.prev_win_opts)
    end
    vim.cmd("drop " .. escaped)
    return
  end

  -- デフォルト "edit"
  if view.split == "floating" then
    pcall(api.nvim_win_close, 0, true)
    local target = find_edit_window(view)
    if target then
      api.nvim_set_current_win(target)
    end
  elseif view.split ~= "no" then
    local target = find_edit_window(view)
    if target then
      api.nvim_set_current_win(target)
    else
      vim.cmd("rightbelow vsplit")
    end
  else
    -- split="no" で既存ウィンドウをそのまま使っていた場合は元のウィンドウ設定を復元
    view_mod.restore_win_opts(api.nvim_get_current_win(), view.prev_win_opts)
  end
  vim.cmd("edit " .. escaped)
end

---@type table<string, fun(view: LuafxView, arg?: any)>
local handlers = {}

handlers.open = function(view, arg)
  local row = view:get_cursor_row()
  local cur = view:get_current_item()
  if not cur then
    return
  end

  -- 複数選択があれば選択されたファイルを順に開く
  local targets = view.tree:get_targets(row)
  if #targets > 1 then
    for _, item in ipairs(targets) do
      if not item.is_dir then
        open_file_path(view, item.path, arg)
      end
    end
    view.tree:clear_selection()
    return
  end

  if cur.is_root then
    if not fs.is_root(cur.path) then
      do_cd(view, fs.dirname(cur.path), cur.path)
    end
    return
  end

  if cur.is_symlink and cur.stat_loaded == false then
    cur.is_dir = fs.is_dir(cur.path)
    cur.stat_loaded = true
  end

  if cur.is_dir and (not arg or arg == "" or arg == "edit") then
    do_cd(view, cur.path)
    return
  end

  if not cur.is_dir then
    open_file_path(view, cur.path, arg)
  else
    -- vsplit 等でディレクトリを指定された場合は新規 luafx で開く
    if arg == "vsplit" then
      view_mod.open({ path = cur.path, split = "vertical", buffer_name = "temp", resume = false })
    else
      do_cd(view, cur.path)
    end
  end
end

handlers.drop = function(view)
  local cur = view:get_current_item()
  if not cur then
    return
  end
  if cur.is_symlink and cur.stat_loaded == false then
    cur.is_dir = fs.is_dir(cur.path)
    cur.stat_loaded = true
  end
  if cur.is_dir then
    if cur.is_root then
      if not fs.is_root(cur.path) then
        do_cd(view, fs.dirname(cur.path), cur.path)
      end
    else
      do_cd(view, cur.path)
    end
    return
  end
  open_file_path(view, cur.path, "drop")
end

handlers.open_directory = function(view)
  local cur = view:get_current_item()
  if not cur then
    return
  end
  if cur.is_symlink and cur.stat_loaded == false then
    cur.is_dir = fs.is_dir(cur.path)
    cur.stat_loaded = true
  end
  if cur.is_root then
    if not fs.is_root(cur.path) then
      do_cd(view, fs.dirname(cur.path), cur.path)
    end
  elseif cur.is_dir then
    do_cd(view, cur.path)
  end
end

handlers.open_or_close_tree = function(view)
  local cur = view:get_current_item()
  if not cur then
    return
  end
  if cur.is_root then
    return
  end
  if cur.is_symlink and cur.stat_loaded == false then
    cur.is_dir = fs.is_dir(cur.path)
    cur.stat_loaded = true
  end
  if cur.is_dir then
    view.tree:toggle_expand(cur.path)
    view:render(cur.path)
  else
    open_file_path(view, cur.path, "drop")
  end
end

handlers.cd = function(view, arg)
  local target
  if type(arg) == "table" then
    target = arg[1]
  elseif type(arg) == "string" then
    target = arg
  end

  if not target or target == "" then
    -- defx#do_action('cd') 引数なしはホームディレクトリへ移動
    do_cd(view, "~")
    return
  end

  if target == ".." then
    local old_root = view.tree.root
    if not fs.is_root(old_root) then
      do_cd(view, fs.dirname(old_root), old_root)
    end
    return
  end

  do_cd(view, target)
end

handlers.copy = function(view)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    return
  end
  local paths = {}
  for _, item in ipairs(targets) do
    paths[#paths + 1] = item.path
  end
  M.clipboard = { mode = "copy", paths = paths }
  view.tree:clear_selection()
  view:render()
  notify(string.format("Copied %d item(s)", #paths))
end

handlers.move = function(view)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    return
  end
  local paths = {}
  for _, item in ipairs(targets) do
    paths[#paths + 1] = item.path
  end
  M.clipboard = { mode = "move", paths = paths }
  view.tree:clear_selection()
  view:render()
  notify(string.format("Marked %d item(s) to move", #paths))
end

handlers.paste = function(view)
  if not M.clipboard.mode or #M.clipboard.paths == 0 then
    notify("Clipboard is empty", vim.log.levels.WARN)
    return
  end

  local dest_dir = view.tree:get_target_dir(view:get_cursor_row())
  local mode = M.clipboard.mode

  -- Phase 1: 衝突確認 (Overwrite / Rename / Cancel / Skip) を実行前にすべて同期で確定する
  ---@type LuafxPasteOp[]
  local ops = {}
  local planned_dsts = {}
  local cancelled = false

  for _, src in ipairs(M.clipboard.paths) do
    if cancelled then
      break
    end
    local norm_src = fs.normalize(src)
    if not fs.exists(norm_src) then
      notify("Source no longer exists: " .. fs.basename(norm_src), vim.log.levels.WARN)
    else
      local name = fs.basename(norm_src)
      local dst = fs.join(dest_dir, name)
      local overwrite = false

      while dst and (fs.exists(dst) or planned_dsts[fs.normalize(dst)]) do
        local cur_name = fs.basename(dst)
        local choice = M._getchar(
          string.format("Exists (%s): (o)verwrite / (r)ename / (c)ancel / (s)kip: ", cur_name)
        ):lower()
        if choice == "o" then
          if norm_src == fs.normalize(dst) then
            notify("Cannot overwrite same path: " .. cur_name, vim.log.levels.WARN)
            dst = nil
          else
            overwrite = true
          end
          break
        elseif choice == "r" then
          local new_name = vim.trim(M._input("Rename to: ", cur_name))
          if new_name == "" then
            dst = nil
            break
          end
          dst = fs.join(dest_dir, new_name)
          overwrite = false
        elseif choice == "s" then
          dst = nil
          break
        else
          -- "c" または <Esc> / <C-c> 等でペースト全体をキャンセル
          dst = nil
          cancelled = true
          break
        end
      end

      if dst then
        local norm_dst = fs.normalize(dst)
        if fs.is_dir(norm_src) and fs.is_subpath(norm_src, norm_dst) then
          notify("Cannot " .. mode .. " directory into itself: " .. name, vim.log.levels.ERROR)
        else
          planned_dsts[norm_dst] = true
          ops[#ops + 1] = { src = norm_src, dst = norm_dst, overwrite = overwrite }
        end
      end
    end
  end

  if cancelled or #ops == 0 then
    return
  end

  if mode == "move" then
    M.clipboard = { mode = nil, paths = {} }
  end

  -- Phase 2: 同期実行 (async_paste = false) または libuv 非同期直列キュー実行 (既定)
  if config.values.async_paste == false then
    local last_dst = nil
    local done_count = 0
    for _, op in ipairs(ops) do
      if op.overwrite then
        fs.remove_recursive(op.dst)
      end
      local ok, err
      if mode == "copy" then
        ok, err = fs.copy_entry(op.src, op.dst)
      else
        ok, err = fs.move_entry(op.src, op.dst)
      end
      if ok then
        done_count = done_count + 1
        last_dst = op.dst
      else
        notify(err or ("Failed to " .. mode .. ": " .. op.src), vim.log.levels.ERROR)
      end
    end

    view_mod.refresh_all()
    if last_dst then
      view:render(last_dst)
    end
    if done_count > 0 then
      notify(string.format("%s %d item(s)", mode == "copy" and "Copied" or "Moved", done_count))
    end
    return
  end

  jobs.enqueue({
    mode = mode,
    ops = ops,
    on_progress = function()
      view_mod.render_all()
    end,
    on_done = function(res)
      for _, err in ipairs(res.errors) do
        notify(err, vim.log.levels.ERROR)
      end
      view_mod.refresh_all()
      if res.last_dst and api.nvim_buf_is_valid(view.bufnr) and view.tree:find_row(res.last_dst) then
        view:render(res.last_dst)
      end
      if res.done_count > 0 then
        notify(string.format("%s %d item(s)", mode == "copy" and "Copied" or "Moved", res.done_count))
      end
    end,
  })
  view_mod.render_all()
end

handlers.new_directory = function(view)
  local base_dir = view.tree:get_target_dir(view:get_cursor_row())
  local name = vim.trim(M._input("New directory: ", ""))
  if name == "" then
    return
  end
  local target = fs.join(base_dir, name)
  if fs.exists(target) then
    notify("Already exists: " .. name, vim.log.levels.WARN)
    return
  end
  local ok, err = fs.mkdir(target)
  if not ok then
    notify(err or "Failed to create directory", vim.log.levels.ERROR)
    return
  end
  view_mod.refresh_all()
  view:render(target)
end

handlers.new_file = function(view)
  local base_dir = view.tree:get_target_dir(view:get_cursor_row())
  local name = vim.trim(M._input("New file: ", ""))
  if name == "" then
    return
  end
  local is_dir_req = name:sub(-1) == "/"
  local target = fs.join(base_dir, name)
  if fs.exists(target) then
    notify("Already exists: " .. name, vim.log.levels.WARN)
    return
  end
  local ok, err = is_dir_req and fs.mkdir(target) or fs.touch(target)
  if not ok then
    notify(err or "Failed to create file", vim.log.levels.ERROR)
    return
  end
  view_mod.refresh_all()
  view:render(target)
end

handlers.new_multiple_files = function(view)
  local base_dir = view.tree:get_target_dir(view:get_cursor_row())
  local raw = vim.trim(M._input("New files (space separated, trailing / for dir): ", ""))
  if raw == "" then
    return
  end
  local first_created = nil
  for token in raw:gmatch("%S+") do
    local is_dir_req = token:sub(-1) == "/"
    local target = fs.join(base_dir, token)
    if not fs.exists(target) then
      local ok, err = is_dir_req and fs.mkdir(target) or fs.touch(target)
      if ok then
        first_created = first_created or target
      else
        notify(err or ("Failed to create: " .. token), vim.log.levels.ERROR)
      end
    end
  end
  view_mod.refresh_all()
  if first_created then
    view:render(first_created)
  end
end

handlers.rename = function(view)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    return
  end
  local last_dst = nil
  for _, item in ipairs(targets) do
    local new_name = vim.trim(M._input("Rename: ", item.name))
    if new_name ~= "" and new_name ~= item.name then
      local dst = fs.join(fs.dirname(item.path), new_name)
      if fs.exists(dst) then
        local ans = M._input(string.format("Overwrite %s? [y/N]: ", new_name), ""):lower()
        if ans ~= "y" and ans ~= "yes" then
          dst = nil
        else
          fs.remove_recursive(dst)
        end
      end
      if dst then
        local ok, err = fs.move_entry(item.path, dst)
        if ok then
          last_dst = dst
        else
          notify(err or ("Failed to rename: " .. item.name), vim.log.levels.ERROR)
        end
      end
    end
  end
  view.tree:clear_selection()
  view_mod.refresh_all()
  if last_dst then
    view:render(last_dst)
  end
end

handlers.remove_trash = function(view)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    return
  end
  local label = #targets == 1 and targets[1].name or string.format("%d items", #targets)
  if not M._confirm(string.format("Move %s to trash? [y/N]: ", label)) then
    return
  end
  view.tree:clear_selection()

  if config.values.async_paste == false then
    local removed = 0
    for _, item in ipairs(targets) do
      local ok, err = fs.move_to_trash(item.path, { trash_command = config.values.trash_command })
      if ok then
        removed = removed + 1
      else
        notify(err or ("Failed to trash: " .. item.name), vim.log.levels.ERROR)
      end
    end
    view_mod.refresh_all()
    if removed > 0 then
      notify(string.format("Trashed %d item(s)", removed))
    end
    return
  end

  local ops = {}
  for _, item in ipairs(targets) do
    ops[#ops + 1] = { src = item.path, dst = "", overwrite = false }
  end
  jobs.enqueue({
    mode = "trash",
    ops = ops,
    trash_command = config.values.trash_command,
    on_progress = function()
      view_mod.render_all()
    end,
    on_done = function(res)
      for _, err in ipairs(res.errors) do
        notify(err, vim.log.levels.ERROR)
      end
      view_mod.refresh_all()
      if res.done_count > 0 then
        notify(string.format("Trashed %d item(s)", res.done_count))
      end
    end,
  })
  view_mod.render_all()
end

handlers.remove = function(view)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    return
  end
  local label = #targets == 1 and targets[1].name or string.format("%d items", #targets)
  if not M._confirm(string.format("Permanently delete %s? [y/N]: ", label)) then
    return
  end
  view.tree:clear_selection()

  if config.values.async_paste == false then
    local removed = 0
    for _, item in ipairs(targets) do
      local ok, err = fs.remove_recursive(item.path)
      if ok then
        removed = removed + 1
      else
        notify(err or ("Failed to delete: " .. item.name), vim.log.levels.ERROR)
      end
    end
    view_mod.refresh_all()
    if removed > 0 then
      notify(string.format("Deleted %d item(s)", removed))
    end
    return
  end

  local ops = {}
  for _, item in ipairs(targets) do
    ops[#ops + 1] = { src = item.path, dst = "", overwrite = false }
  end
  jobs.enqueue({
    mode = "delete",
    ops = ops,
    on_progress = function()
      view_mod.render_all()
    end,
    on_done = function(res)
      for _, err in ipairs(res.errors) do
        notify(err, vim.log.levels.ERROR)
      end
      view_mod.refresh_all()
      if res.done_count > 0 then
        notify(string.format("Deleted %d item(s)", res.done_count))
      end
    end,
  })
  view_mod.render_all()
end

handlers.execute_system = function(view)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    return
  end
  for _, item in ipairs(targets) do
    if vim.ui and vim.ui.open then
      local _, err = vim.ui.open(item.path)
      if err then
        notify("Failed to open: " .. tostring(err), vim.log.levels.ERROR)
      end
    else
      notify("vim.ui.open is not available", vim.log.levels.ERROR)
    end
  end
end

handlers.execute_command = function(view)
  local row = view:get_cursor_row()
  local targets = view.tree:get_targets(row)
  local cwd = view.tree:get_target_dir(row)
  local cmd = vim.trim(M._input("Command: ", "", "shellcmd"))
  if cmd == "" then
    return
  end

  local escaped_paths = {}
  for _, item in ipairs(targets) do
    escaped_paths[#escaped_paths + 1] = fn.shellescape(item.path)
  end
  local joined = table.concat(escaped_paths, " ")
  local full_cmd
  if cmd:find("{}", 1, true) then
    full_cmd = cmd:gsub("{}", function()
      return joined
    end)
  elseif joined ~= "" then
    full_cmd = cmd .. " " .. joined
  else
    full_cmd = cmd
  end

  local shell_cmd = fs.is_windows() and { "cmd", "/c", full_cmd } or { "sh", "-c", full_cmd }
  local res = vim.system(shell_cmd, { cwd = cwd, text = true }):wait()
  local out = vim.trim((res.stdout or "") .. "\n" .. (res.stderr or ""))
  if out ~= "" then
    notify(out, res.code == 0 and vim.log.levels.INFO or vim.log.levels.ERROR)
  elseif res.code ~= 0 then
    notify("Command exited with code " .. tostring(res.code), vim.log.levels.ERROR)
  end
  view_mod.refresh_all()
end

handlers.toggle_ignored_files = function(view)
  local cur = view:get_current_item()
  view.tree:toggle_ignored()
  view:render(cur and cur.path or nil)
end

handlers.toggle_symlink_target = function(view)
  local cur = view:get_current_item()
  view.show_symlink_target = not view.show_symlink_target
  view:render(cur and cur.path or nil)
  notify(view.show_symlink_target and "Symlink target: ON" or "Symlink target: OFF")
end

handlers.toggle_select = function(view, arg)
  local row = view:get_cursor_row()
  local cur = view:get_current_item()
  if not cur or cur.is_root then
    if type(arg) == "table" and arg.move then
      view:set_cursor_row(row + arg.move)
    end
    return
  end
  view.tree:toggle_select(cur.path)
  view:render(cur.path)
  if type(arg) == "table" and arg.move then
    view:set_cursor_row(row + arg.move)
  end
end

handlers.toggle_select_visual = function(view)
  local mode = fn.mode()
  local line1, line2
  if mode == "v" or mode == "V" or mode == "\22" then
    line1 = fn.line("v")
    line2 = fn.line(".")
    -- Visual モードを抜ける
    api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  else
    line1 = fn.line("'<")
    line2 = fn.line("'>")
  end
  if line1 > 0 and line2 > 0 then
    view.tree:toggle_select_range(line1, line2)
    view:render()
  end
end

handlers.toggle_select_all = function(view)
  local cur = view:get_current_item()
  view.tree:toggle_select_all()
  view:render(cur and cur.path or nil)
end

handlers.yank_path = function(view, modifier)
  local targets = view.tree:get_targets(view:get_cursor_row())
  if #targets == 0 then
    local cur = view:get_current_item()
    if cur then
      targets = { cur }
    else
      return
    end
  end
  local out = {}
  for _, item in ipairs(targets) do
    local p = item.path
    if type(modifier) == "string" and modifier ~= "" then
      p = fn.fnamemodify(p, modifier)
    end
    out[#out + 1] = p
  end
  local text = table.concat(out, "\n")
  pcall(fn.setreg, '"', text)
  pcall(fn.setreg, "+", text)
  if next(view.tree.selected) ~= nil then
    local cur = view:get_current_item()
    view.tree:clear_selection()
    view:render(cur and cur.path or nil)
  end
  notify("Yanked: " .. text)
end

handlers.toggle_columns = function(view, cols)
  local target_cols = config.parse_columns(cols or config.values.toggle_columns)
  local cur_str = table.concat(view.columns, ":")
  local tgt_str = table.concat(target_cols, ":")
  if cur_str == tgt_str then
    view.columns = vim.deepcopy(view.default_columns)
  else
    view.columns = target_cols
  end
  local cur = view:get_current_item()
  local want_fast = not view:needs_stat()
  local need_refresh = (not want_fast) and (view.tree.fast_stat == true)
  view.tree.fast_stat = want_fast
  if need_refresh then
    view.tree:refresh()
  end
  view:render(cur and cur.path or nil)
end

handlers.sort = function(view, arg)
  local cur = view:get_current_item()
  local keep_path = cur and cur.path or nil

  if arg == nil or arg == "" then
    local arrow = view.tree.sort_order == "desc" and "↓" or "↑"
    local ch = M._getchar(
      string.format("Sort [%s %s]: (f)ilename (t)ype (s)ize (m)time (r)everse: ", view.tree.sort, arrow)
    ):lower()
    local key_map = {
      f = "filename",
      t = "type",
      s = "size",
      m = "time",
    }
    if ch == "r" then
      view.tree:reverse_sort()
    elseif key_map[ch] then
      view.tree:set_sort(key_map[ch])
    else
      return
    end
  elseif type(arg) == "table" then
    if arg.reverse then
      view.tree:reverse_sort()
    elseif arg.by or arg[1] then
      view.tree:set_sort(arg.by or arg[1], arg.order or arg[2])
    end
  elseif type(arg) == "string" then
    if arg == "reverse" then
      view.tree:reverse_sort()
    else
      view.tree:set_sort(arg)
    end
  end

  view.tree.fast_stat = not view:needs_stat()
  view:render(keep_path)
  local arrow = view.tree.sort_order == "desc" and "↓" or "↑"
  notify(string.format("Sorted by %s (%s %s)", view.tree.sort, view.tree.sort_order, arrow))
end

handlers.redraw = function(view)
  local cur = view:get_current_item()
  view:clear_dir_size_cache()
  view.tree:refresh()
  view:render(cur and cur.path or nil)
end

handlers.print = function(view)
  local cur = view:get_current_item()
  if not cur then
    return
  end
  local info = cur.path
  if not cur.is_dir then
    local sz, mt = cur.size, cur.mtime
    if cur.stat_loaded == false then
      local st = vim.uv.fs_lstat(cur.path)
      if st then
        sz = st.size or 0
        mt = (st.mtime and st.mtime.sec) or 0
        cur.size, cur.mtime, cur.stat_loaded = sz, mt, true
      end
    end
    info = string.format("%s  (%s, %s)", cur.path, vim.trim(fs.format_size(sz)), fs.format_time(mt))
  end
  notify(info)
end

handlers["repeat"] = function(view)
  if view.last_action then
    M.run(view, view.last_action.name, view.last_action.arg, true)
  end
end

handlers.quit = function(view)
  local win = api.nvim_get_current_win()
  -- split="vertical"/"horizontal"/"floating" のように新規ウィンドウを作った場合のみウィンドウごと閉じる
  if view.split ~= "no" then
    pcall(api.nvim_win_close, win, true)
    if view.prev_win and api.nvim_win_is_valid(view.prev_win) then
      pcall(api.nvim_set_current_win, view.prev_win)
    end
    return
  end

  -- split="no" で既存パネル内に開いていた場合はパネルを維持し、元のバッファ＆ウィンドウ設定を復元
  view_mod.restore_win_opts(win, view.prev_win_opts)
  if view.prev_buf and api.nvim_buf_is_valid(view.prev_buf) and view.prev_buf ~= view.bufnr then
    api.nvim_win_set_buf(win, view.prev_buf)
    return
  end

  -- 他に表示できる通常バッファがあればそちらへ、無ければ空バッファ
  for _, b in ipairs(api.nvim_list_bufs()) do
    if b ~= view.bufnr and api.nvim_buf_is_valid(b) and fn.buflisted(b) == 1 and not view_mod.get_by_buf(b) then
      api.nvim_win_set_buf(win, b)
      return
    end
  end
  vim.cmd("enew")
end

---@param view LuafxView
---@param name string
---@param arg? any
---@param is_repeat? boolean
function M.run(view, name, arg, is_repeat)
  local handler = handlers[name]
  if not handler then
    notify("Unknown action: " .. tostring(name), vim.log.levels.ERROR)
    return
  end
  if not is_repeat and name ~= "repeat" and name ~= "quit" and name ~= "redraw" and name ~= "print" then
    view.last_action = { name = name, arg = arg }
  end
  handler(view, arg)
end

M.handlers = handlers

return M
