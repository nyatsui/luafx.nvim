local uv = vim.uv
local fn = vim.fn

local M = {}

---@return boolean
function M.is_windows()
  return fn.has("win32") == 1 or fn.has("win64") == 1
end

---@return boolean
function M.is_macos()
  return fn.has("mac") == 1 or fn.has("macunix") == 1
end

---@param path string
---@return string
function M.normalize(path)
  if not path or path == "" then
    return M.normalize(fn.getcwd() or uv.cwd() or ".")
  end
  local expanded = fn.expand(path)
  local norm = vim.fs.normalize(expanded)
  -- ルート以外では末尾スラッシュを除去
  if #norm > 1 and norm:sub(-1) == "/" then
    if not (M.is_windows() and norm:match("^%a:/$")) then
      norm = norm:sub(1, -2)
    end
  end
  return norm
end

---@param path string
---@return boolean
function M.is_root(path)
  local norm = M.normalize(path)
  if norm == "/" then
    return true
  end
  if M.is_windows() and norm:match("^%a:/?$") then
    return true
  end
  return false
end

---@param ... string
---@return string
function M.join(...)
  local parts = { ... }
  local clean = {}
  for i, part in ipairs(parts) do
    if part and part ~= "" then
      local p = part:gsub("\\", "/")
      if i > 1 then
        p = p:gsub("^/+", "")
      end
      if #p > 1 then
        p = p:gsub("/+$", "")
      end
      if p ~= "" then
        clean[#clean + 1] = p
      end
    end
  end
  if #clean == 0 then
    return ""
  end
  local joined = table.concat(clean, "/"):gsub("//+", "/")
  return M.normalize(joined)
end

---@param path string
---@return string
function M.dirname(path)
  local norm = M.normalize(path)
  if M.is_root(norm) then
    return norm
  end
  local parent = vim.fs.dirname(norm)
  if not parent or parent == "" then
    return norm
  end
  return M.normalize(parent)
end

---@param path string
---@return string
function M.basename(path)
  local norm = M.normalize(path)
  if M.is_root(norm) then
    return norm
  end
  return vim.fs.basename(norm)
end

---@param path string
---@return boolean
function M.exists(path)
  return uv.fs_lstat(path) ~= nil
end

---@param path string
---@return boolean
function M.is_dir(path)
  local st = uv.fs_stat(path)
  return st ~= nil and st.type == "directory"
end

---@param parent string
---@param child string
---@return boolean
function M.is_subpath(parent, child)
  local p = M.normalize(parent)
  local c = M.normalize(child)
  if p == c then
    return true
  end
  local prefix = p:sub(-1) == "/" and p or (p .. "/")
  return vim.startswith(c, prefix)
end

---@class LuafxFsEntry
---@field name string
---@field path string
---@field is_dir boolean
---@field is_symlink boolean
---@field is_broken_symlink boolean
---@field symlink_target? string
---@field is_executable boolean
---@field is_readonly boolean
---@field size integer
---@field mtime integer
---@field file_type string

---@param name string
---@param patterns string[]
---@return boolean
local function is_ignored(name, patterns)
  for _, pat in ipairs(patterns or {}) do
    if name:match(pat) then
      return true
    end
  end
  return false
end

---@param name string
---@return string
local function ext_of(name)
  local ext = name:match(".+%.([^.]+)$")
  return ext and ext:lower() or ""
end

---@param dir string
---@param opts? { show_ignored?: boolean, ignored_patterns?: string[], sort?: string, sort_order?: "asc"|"desc", sort_dirs_first?: boolean, dir_sizes?: table<string, integer>, fast?: boolean }
---@return LuafxFsEntry[]
---@return string?
function M.scandir(dir, opts)
  opts = opts or {}
  local norm_dir = M.normalize(dir)
  local handle, err = uv.fs_scandir(norm_dir)
  if not handle then
    return {}, err or ("Failed to scan directory: " .. norm_dir)
  end

  local show_ignored = opts.show_ignored == true
  local patterns = opts.ignored_patterns or { "^%." }
  local fast = opts.fast == true
  local entries = {}

  while true do
    local name, ftype = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if show_ignored or not is_ignored(name, patterns) then
      local full = M.join(norm_dir, name)
      if fast and (ftype == "file" or ftype == "directory") then
        -- Fast path: use readdir d_type directly with zero per-entry stat syscalls
        -- (avoids blocking on Samba/CIFS mount points or 10k-file directories).
        local is_dir = ftype == "directory"
        local ext = is_dir and "" or ext_of(name)
        local cached_size = is_dir and opts.dir_sizes and opts.dir_sizes[full] or 0
        entries[#entries + 1] = {
          name = name,
          path = full,
          is_dir = is_dir,
          is_symlink = false,
          is_broken_symlink = false,
          symlink_target = nil,
          is_executable = false,
          is_readonly = false,
          size = cached_size,
          mtime = 0,
          file_type = is_dir and "dir" or (ext ~= "" and ext or "file"),
          stat_loaded = false,
        }
      elseif fast and ftype == "link" then
        -- Read symlink target locally without stat'ing the target (safe for SMB symlinks);
        -- View hydrates is_dir / is_broken_symlink asynchronously on libuv's threadpool.
        local symlink_target = uv.fs_readlink(full)
        entries[#entries + 1] = {
          name = name,
          path = full,
          is_dir = false,
          is_symlink = true,
          is_broken_symlink = false,
          symlink_target = symlink_target,
          is_executable = false,
          is_readonly = false,
          size = 0,
          mtime = 0,
          file_type = "link",
          stat_loaded = false,
        }
      else
        local lstat = uv.fs_lstat(full)
        local is_symlink = (ftype == "link") or (lstat ~= nil and lstat.type == "link")
        local stat = is_symlink and uv.fs_stat(full) or lstat
        local is_broken = is_symlink and (stat == nil)
        local symlink_target = nil
        if is_symlink then
          symlink_target = uv.fs_readlink(full)
        end

        local effective = stat or lstat
        local is_dir = (stat ~= nil and stat.type == "directory") or (not is_symlink and ftype == "directory")
        local mode = effective and effective.mode or 0
        local is_exec = (not is_dir) and (bit.band(mode, 73) ~= 0) -- 0111
        local is_ro = (not M.is_windows()) and (bit.band(mode, 146) == 0) -- 0222
        local ext = is_dir and "" or ext_of(name)

        local cached_size = is_dir and opts.dir_sizes and opts.dir_sizes[full] or nil
        entries[#entries + 1] = {
          name = name,
          path = full,
          is_dir = is_dir,
          is_symlink = is_symlink,
          is_broken_symlink = is_broken,
          symlink_target = symlink_target,
          is_executable = is_exec,
          is_readonly = is_ro,
          size = cached_size or (effective and effective.size or 0),
          mtime = (effective and effective.mtime and effective.mtime.sec) or 0,
          file_type = is_dir and "dir" or (is_symlink and "link" or (ext ~= "" and ext or "file")),
          stat_loaded = true,
        }
      end
    end
  end

  local sort_by = opts.sort or "filename"
  local desc = opts.sort_order == "desc"
  local dirs_first = opts.sort_dirs_first ~= false

  local function cmp_name(a, b, reverse)
    local la = a.name:lower()
    local lb = b.name:lower()
    if la ~= lb then
      if reverse then
        return la > lb
      end
      return la < lb
    end
    if reverse then
      return a.name > b.name
    end
    return a.name < b.name
  end

  table.sort(entries, function(a, b)
    if dirs_first and a.is_dir ~= b.is_dir then
      return a.is_dir
    end

    if sort_by == "size" then
      if a.size ~= b.size then
        if desc then
          return a.size > b.size
        end
        return a.size < b.size
      end
      return cmp_name(a, b, false)
    elseif sort_by == "time" then
      if a.mtime ~= b.mtime then
        if desc then
          return a.mtime > b.mtime
        end
        return a.mtime < b.mtime
      end
      return cmp_name(a, b, false)
    elseif sort_by == "type" then
      local ta = a.file_type:lower()
      local tb = b.file_type:lower()
      if ta ~= tb then
        if desc then
          return ta > tb
        end
        return ta < tb
      end
      return cmp_name(a, b, false)
    end

    -- filename
    return cmp_name(a, b, desc)
  end)

  return entries, nil
end

---@param path string
---@return boolean, string?
function M.mkdir(path)
  local norm = M.normalize(path)
  local ok = fn.mkdir(norm, "p")
  if ok == 1 then
    return true, nil
  end
  return false, "Failed to create directory: " .. norm
end

---@param path string
---@return boolean, string?
function M.touch(path)
  local norm = M.normalize(path)
  local parent = M.dirname(norm)
  if parent ~= "" and not M.exists(parent) then
    local ok, err = M.mkdir(parent)
    if not ok then
      return false, err
    end
  end
  if M.exists(norm) then
    return true, nil
  end
  local fd, err = uv.fs_open(norm, "w", 420) -- 0644
  if not fd then
    return false, err or ("Failed to create file: " .. norm)
  end
  uv.fs_close(fd)
  return true, nil
end

---@param path string
---@return boolean, string?
function M.remove_recursive(path)
  local norm = M.normalize(path)
  local lstat = uv.fs_lstat(norm)
  if not lstat then
    return true, nil
  end

  if lstat.type == "directory" then
    local handle, err = uv.fs_scandir(norm)
    if not handle then
      return false, err
    end
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local ok, rerr = M.remove_recursive(M.join(norm, name))
      if not ok then
        return false, rerr
      end
    end
    local ok, rerr = uv.fs_rmdir(norm)
    if not ok then
      return false, rerr
    end
    return true, nil
  end

  local ok, uerr = uv.fs_unlink(norm)
  if not ok then
    return false, uerr
  end
  return true, nil
end

---@param src string
---@param dst string
---@return boolean, string?
function M.copy_entry(src, dst)
  local norm_src = M.normalize(src)
  local norm_dst = M.normalize(dst)
  if norm_src == norm_dst then
    return false, "Source and destination are the same: " .. norm_src
  end
  local lstat = uv.fs_lstat(norm_src)
  if not lstat then
    return false, "Source does not exist: " .. norm_src
  end

  if lstat.type == "directory" then
    if M.is_subpath(norm_src, norm_dst) then
      return false, "Cannot copy directory into itself: " .. norm_src
    end
    local ok, merr = M.mkdir(norm_dst)
    if not ok then
      return false, merr
    end
    local handle, serr = uv.fs_scandir(norm_src)
    if not handle then
      return false, serr
    end
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local cok, cerr = M.copy_entry(M.join(norm_src, name), M.join(norm_dst, name))
      if not cok then
        return false, cerr
      end
    end
    return true, nil
  end

  local dst_parent = M.dirname(norm_dst)
  if dst_parent ~= "" and not M.exists(dst_parent) then
    local ok, merr = M.mkdir(dst_parent)
    if not ok then
      return false, merr
    end
  end

  if lstat.type == "link" then
    local target, rerr = uv.fs_readlink(norm_src)
    if not target then
      return false, rerr
    end
    if M.exists(norm_dst) then
      M.remove_recursive(norm_dst)
    end
    local ok, syerr = uv.fs_symlink(target, norm_dst)
    if not ok then
      return false, syerr
    end
    return true, nil
  end

  local ok, cerr = uv.fs_copyfile(norm_src, norm_dst)
  if not ok then
    return false, cerr
  end
  return true, nil
end

---@param src string
---@param dst string
---@return boolean, string?
function M.move_entry(src, dst)
  local norm_src = M.normalize(src)
  local norm_dst = M.normalize(dst)
  if norm_src == norm_dst then
    return true, nil
  end
  local lstat = uv.fs_lstat(norm_src)
  if not lstat then
    return false, "Source does not exist: " .. norm_src
  end
  if lstat.type == "directory" and M.is_subpath(norm_src, norm_dst) then
    return false, "Cannot move directory into itself: " .. norm_src
  end

  local dst_parent = M.dirname(norm_dst)
  if dst_parent ~= "" and not M.exists(dst_parent) then
    local ok, merr = M.mkdir(dst_parent)
    if not ok then
      return false, merr
    end
  end

  local ok = uv.fs_rename(norm_src, norm_dst)
  if ok then
    return true, nil
  end

  -- 異なるファイルシステム間など rename が失敗した場合は copy + remove
  local cok, cerr = M.copy_entry(norm_src, norm_dst)
  if not cok then
    return false, cerr
  end
  return M.remove_recursive(norm_src)
end

---@param dir string
---@param name string
---@return string
function M.unique_path(dir, name)
  local candidate = M.join(dir, name)
  if not M.exists(candidate) then
    return candidate
  end
  local stem, ext = name:match("^(.+)(%.[^.]+)$")
  if not stem then
    stem, ext = name, ""
  end
  for i = 1, 9999 do
    local next_name = string.format("%s_%d%s", stem, i, ext)
    local next_path = M.join(dir, next_name)
    if not M.exists(next_path) then
      return next_path
    end
  end
  return M.join(dir, string.format("%s_%d%s", stem, os.time(), ext))
end

---@param cmd string[]
---@return boolean, string?
local function run_sync(cmd)
  local res = vim.system(cmd, { text = true }):wait()
  if res.code == 0 then
    return true, nil
  end
  local msg = vim.trim((res.stderr or "") .. " " .. (res.stdout or ""))
  return false, msg ~= "" and msg or ("Command exited with code " .. tostring(res.code))
end

---@param cmd string[]
---@param cb fun(ok: boolean, err?: string)
local function run_async(cmd, cb)
  local ok_start, err_start = pcall(vim.system, cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code == 0 then
        cb(true, nil)
      else
        local msg = vim.trim((res.stderr or "") .. " " .. (res.stdout or ""))
        cb(false, msg ~= "" and msg or ("Command exited with code " .. tostring(res.code)))
      end
    end)
  end)
  if not ok_start then
    vim.schedule(function()
      cb(false, tostring(err_start))
    end)
  end
end

---@param path string
---@param opts? { trash_command?: string[]|fun(path: string): boolean, string? }
---@return boolean, string?
function M.move_to_trash(path, opts)
  opts = opts or {}
  local norm = M.normalize(path)
  if not M.exists(norm) then
    return false, "Path does not exist: " .. norm
  end

  if type(opts.trash_command) == "function" then
    return opts.trash_command(norm)
  elseif type(opts.trash_command) == "table" and #opts.trash_command > 0 then
    local cmd = vim.deepcopy(opts.trash_command)
    cmd[#cmd + 1] = norm
    return run_sync(cmd)
  end

  if M.is_macos() then
    if fn.executable("trash") == 1 then
      local ok = run_sync({ "trash", norm })
      if ok then
        return true, nil
      end
    elseif fn.executable("osascript") == 1 then
      local escaped = norm:gsub("\\", "\\\\"):gsub('"', '\\"')
      local script = string.format('tell application "Finder" to move POSIX file "%s" to trash', escaped)
      local ok = run_sync({ "osascript", "-e", script })
      if ok then
        return true, nil
      end
    end
    -- ヘッドレス / ネットワークボリューム等で trash が使えない場合のフォールバック: ~/.Trash へ重複回避移動
    local trash_dir = M.normalize("~/.Trash")
    if M.is_dir(trash_dir) then
      local dst = M.unique_path(trash_dir, M.basename(norm))
      return M.move_entry(norm, dst)
    end
    return false, "No macOS trash backend available"
  elseif M.is_windows() then
    local escaped = norm:gsub("/", "\\"):gsub("'", "''")
    local ps_cmd
    if M.is_dir(norm) then
      ps_cmd = string.format(
        "Add-Type -AssemblyName Microsoft.VisualBasic; "
          .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory('%s','OnlyErrorDialogs','SendToRecycleBin')",
        escaped
      )
    else
      ps_cmd = string.format(
        "Add-Type -AssemblyName Microsoft.VisualBasic; "
          .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile('%s','OnlyErrorDialogs','SendToRecycleBin')",
        escaped
      )
    end
    local ps = fn.executable("pwsh") == 1 and "pwsh" or "powershell"
    return run_sync({ ps, "-NoProfile", "-NonInteractive", "-Command", ps_cmd })
  else
    -- Linux / BSD
    if fn.executable("gio") == 1 then
      return run_sync({ "gio", "trash", norm })
    elseif fn.executable("trash-put") == 1 then
      return run_sync({ "trash-put", norm })
    end
    -- XDG Trash フォールバック
    local xdg_data = vim.env.XDG_DATA_HOME
    if not xdg_data or xdg_data == "" then
      xdg_data = M.normalize("~/.local/share")
    end
    local trash_files = M.join(xdg_data, "Trash", "files")
    local trash_info = M.join(xdg_data, "Trash", "info")
    local ok1, err1 = M.mkdir(trash_files)
    if not ok1 then
      return false, err1
    end
    local ok2, err2 = M.mkdir(trash_info)
    if not ok2 then
      return false, err2
    end
    local dst = M.unique_path(trash_files, M.basename(norm))
    local mok, merr = M.move_entry(norm, dst)
    if not mok then
      return false, merr
    end
    -- .trashinfo 生成 (FreeDesktop Trash spec)
    local info_path = M.join(trash_info, M.basename(dst) .. ".trashinfo")
    local encoded = norm:gsub("([^%w%-_%.~/])", function(c)
      return string.format("%%%02X", string.byte(c))
    end)
    local info_content = string.format("[Trash Info]\nPath=%s\nDeletionDate=%s\n", encoded, os.date("%Y-%m-%dT%H:%M:%S"))
    local fd = uv.fs_open(info_path, "w", 420)
    if fd then
      uv.fs_write(fd, info_content)
      uv.fs_close(fd)
    end
    return true, nil
  end
end

--- Move one path to trash asynchronously without blocking Neovim's UI loop.
---@param path string
---@param opts? { trash_command?: string[]|fun(path: string): boolean, string?, move_async?: fun(src: string, dst: string, cb: fun(ok: boolean, err?: string)) }
---@param cb fun(ok: boolean, err?: string)
function M.move_to_trash_async(path, opts, cb)
  opts = opts or {}
  local norm = M.normalize(path)
  if not M.exists(norm) then
    vim.schedule(function()
      cb(false, "Path does not exist: " .. norm)
    end)
    return
  end

  local function move_fallback(src, dst, mcb)
    if type(opts.move_async) == "function" then
      opts.move_async(src, dst, mcb)
    else
      vim.schedule(function()
        mcb(M.move_entry(src, dst))
      end)
    end
  end

  if type(opts.trash_command) == "function" then
    vim.schedule(function()
      local ok, err = opts.trash_command(norm)
      cb(ok, err)
    end)
    return
  elseif type(opts.trash_command) == "table" and #opts.trash_command > 0 then
    local cmd = vim.deepcopy(opts.trash_command)
    cmd[#cmd + 1] = norm
    run_async(cmd, cb)
    return
  end

  if M.is_macos() then
    local function fallback_home_trash(prev_err)
      local trash_dir = M.normalize("~/.Trash")
      if M.is_dir(trash_dir) then
        local dst = M.unique_path(trash_dir, M.basename(norm))
        move_fallback(norm, dst, cb)
      else
        cb(false, prev_err or "No macOS trash backend available")
      end
    end
    if fn.executable("trash") == 1 then
      run_async({ "trash", norm }, function(ok, err)
        if ok then
          cb(true, nil)
        else
          fallback_home_trash(err)
        end
      end)
      return
    elseif fn.executable("osascript") == 1 then
      local escaped = norm:gsub("\\", "\\\\"):gsub('"', '\\"')
      local script = string.format('tell application "Finder" to move POSIX file "%s" to trash', escaped)
      run_async({ "osascript", "-e", script }, function(ok, err)
        if ok then
          cb(true, nil)
        else
          fallback_home_trash(err)
        end
      end)
      return
    end
    fallback_home_trash(nil)
  elseif M.is_windows() then
    local escaped = norm:gsub("/", "\\"):gsub("'", "''")
    local ps_cmd
    if M.is_dir(norm) then
      ps_cmd = string.format(
        "Add-Type -AssemblyName Microsoft.VisualBasic; "
          .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory('%s','OnlyErrorDialogs','SendToRecycleBin')",
        escaped
      )
    else
      ps_cmd = string.format(
        "Add-Type -AssemblyName Microsoft.VisualBasic; "
          .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile('%s','OnlyErrorDialogs','SendToRecycleBin')",
        escaped
      )
    end
    local ps = fn.executable("pwsh") == 1 and "pwsh" or "powershell"
    run_async({ ps, "-NoProfile", "-NonInteractive", "-Command", ps_cmd }, cb)
  else
    -- Linux / BSD
    if fn.executable("gio") == 1 then
      run_async({ "gio", "trash", norm }, cb)
      return
    elseif fn.executable("trash-put") == 1 then
      run_async({ "trash-put", norm }, cb)
      return
    end
    local xdg_data = vim.env.XDG_DATA_HOME
    if not xdg_data or xdg_data == "" then
      xdg_data = M.normalize("~/.local/share")
    end
    local trash_files = M.join(xdg_data, "Trash", "files")
    local trash_info = M.join(xdg_data, "Trash", "info")
    local ok1, err1 = M.mkdir(trash_files)
    if not ok1 then
      vim.schedule(function()
        cb(false, err1)
      end)
      return
    end
    local ok2, err2 = M.mkdir(trash_info)
    if not ok2 then
      vim.schedule(function()
        cb(false, err2)
      end)
      return
    end
    local dst = M.unique_path(trash_files, M.basename(norm))
    move_fallback(norm, dst, function(mok, merr)
      if not mok then
        return cb(false, merr)
      end
      local info_path = M.join(trash_info, M.basename(dst) .. ".trashinfo")
      local encoded = norm:gsub("([^%w%-_%.~/])", function(c)
        return string.format("%%%02X", string.byte(c))
      end)
      local info_content = string.format("[Trash Info]\nPath=%s\nDeletionDate=%s\n", encoded, os.date("%Y-%m-%dT%H:%M:%S"))
      local fd = uv.fs_open(info_path, "w", 420)
      if fd then
        uv.fs_write(fd, info_content)
        uv.fs_close(fd)
      end
      cb(true, nil)
    end)
  end
end

--- Move multiple paths to trash asynchronously, batching into a single native
--- trash subprocess when supported (macOS `trash`, Linux `gio trash` / `trash-put`).
---@param paths string[]
---@param opts? { trash_command?: string[]|fun(path: string): boolean, string?, move_async?: fun(src: string, dst: string, cb: fun(ok: boolean, err?: string)), on_item_done?: fun(delta: integer) }
---@param cb fun(done_count: integer, errors: string[])
function M.move_to_trash_batch_async(paths, opts, cb)
  opts = opts or {}
  local norm_paths = {}
  local errors = {}
  local done_count = 0
  for _, p in ipairs(paths or {}) do
    local n = M.normalize(p)
    if M.exists(n) then
      norm_paths[#norm_paths + 1] = n
    else
      errors[#errors + 1] = "Path does not exist: " .. n
    end
  end
  if #norm_paths == 0 then
    vim.schedule(function()
      cb(0, errors)
    end)
    return
  end

  local function run_sequential(list)
    local idx = 0
    local function next_item()
      idx = idx + 1
      if idx > #list then
        return cb(done_count, errors)
      end
      M.move_to_trash_async(list[idx], opts, function(ok, err)
        if ok then
          done_count = done_count + 1
        else
          errors[#errors + 1] = err or ("Failed to trash: " .. list[idx])
        end
        if opts.on_item_done then
          opts.on_item_done(1)
        end
        next_item()
      end)
    end
    next_item()
  end

  -- Fast batched path for standard CLI trash backends (1 subprocess instead of N)
  local batch_prefix = nil
  if not opts.trash_command then
    if M.is_macos() and fn.executable("trash") == 1 then
      batch_prefix = { "trash" }
    elseif not M.is_macos() and not M.is_windows() then
      if fn.executable("gio") == 1 then
        batch_prefix = { "gio", "trash" }
      elseif fn.executable("trash-put") == 1 then
        batch_prefix = { "trash-put" }
      end
    end
  end

  if batch_prefix and #norm_paths > 1 then
    local cmd = vim.deepcopy(batch_prefix)
    for _, n in ipairs(norm_paths) do
      cmd[#cmd + 1] = n
    end
    run_async(cmd, function(ok)
      if ok then
        done_count = done_count + #norm_paths
        if opts.on_item_done then
          opts.on_item_done(#norm_paths)
        end
        return cb(done_count, errors)
      end
      -- Partial or cross-volume failure: count already-trashed items and retry only remaining ones individually
      local remaining = {}
      local already = 0
      for _, n in ipairs(norm_paths) do
        if M.exists(n) then
          remaining[#remaining + 1] = n
        else
          already = already + 1
        end
      end
      if already > 0 then
        done_count = done_count + already
        if opts.on_item_done then
          opts.on_item_done(already)
        end
      end
      if #remaining == 0 then
        return cb(done_count, errors)
      end
      run_sequential(remaining)
    end)
    return
  end

  run_sequential(norm_paths)
end

---@param dir string
---@param cb fun(bytes: integer|nil)
---@return vim.SystemObj|nil
function M.dir_size_async(dir, cb)
  local target = uv.fs_realpath(dir) or M.normalize(dir)
  if not M.is_dir(target) then
    vim.schedule(function()
      cb(nil)
    end)
    return nil
  end

  local cmd
  if M.is_windows() then
    local escaped = target:gsub("/", "\\"):gsub("'", "''")
    local ps = fn.executable("pwsh") == 1 and "pwsh" or "powershell"
    cmd = {
      ps,
      "-NoProfile",
      "-NonInteractive",
      "-Command",
      string.format(
        "(Get-ChildItem -LiteralPath '%s' -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum",
        escaped
      ),
    }
  else
    if fn.executable("du") ~= 1 then
      vim.schedule(function()
        cb(nil)
      end)
      return nil
    end
    cmd = { "du", "-sk", target }
  end

  local ok, obj = pcall(vim.system, cmd, { text = true }, function(res)
    local bytes = nil
    if res and res.stdout and res.stdout ~= "" then
      if M.is_windows() then
        local n = tonumber(vim.trim(res.stdout))
        if n then
          bytes = math.floor(n)
        end
      else
        local kb = tonumber(res.stdout:match("^%s*(%d+)"))
        if kb then
          bytes = kb * 1024
        end
      end
    end
    vim.schedule(function()
      cb(bytes)
    end)
  end)

  if not ok then
    vim.schedule(function()
      cb(nil)
    end)
    return nil
  end
  return obj
end

---@param bytes integer
---@return string
function M.format_size(bytes)
  bytes = bytes or 0
  if bytes < 1024 then
    return string.format("%5dB", bytes)
  elseif bytes < 1024 * 1024 then
    return string.format("%5.1fK", bytes / 1024)
  elseif bytes < 1024 * 1024 * 1024 then
    return string.format("%5.1fM", bytes / (1024 * 1024))
  end
  return string.format("%5.1fG", bytes / (1024 * 1024 * 1024))
end

---@param mtime integer
---@param fmt? string
---@return string
function M.format_time(mtime, fmt)
  if not mtime or mtime <= 0 then
    return ""
  end
  return os.date(fmt or "%Y.%m.%d %H:%M", mtime)
end

return M
