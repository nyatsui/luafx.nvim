local uv = vim.uv
local unpack = table.unpack or unpack

local fs = require("luafx.fs")

local M = {}

--- Wrap a libuv callback so its continuation always runs on Neovim's main loop
--- (avoids E5560 when calling fs.normalize / vim.fn.* while keeping actual I/O
--- off the main thread on the libuv threadpool).
---@param fn function
---@return function
local function sched(fn)
  return function(...)
    local args = { ... }
    local n = select("#", ...)
    vim.schedule(function()
      fn(unpack(args, 1, n))
    end)
  end
end

---@class LuafxPasteOp
---@field src string
---@field dst string
---@field overwrite boolean

---@class LuafxJob
---@field mode "copy"|"move"|"trash"|"delete"
---@field ops LuafxPasteOp[]
---@field trash_command? string[]|fun(path: string): boolean, string?
---@field on_progress? fun(status: table)
---@field on_done? fun(result: { done_count: integer, errors: string[], last_dst: string? })

---@type LuafxJob[]
local queue = {}
---@type table?
local current = nil
local leave_guard_installed = false

local function install_leave_guard()
  if leave_guard_installed then
    return
  end
  leave_guard_installed = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("LuafxAsyncJobs", { clear = true }),
    callback = function()
      if current ~= nil or #queue > 0 then
        vim.notify("[luafx] Waiting for background file operation to finish...", vim.log.levels.WARN)
        M.wait(30000)
      end
    end,
  })
end

--- Recursively remove a path asynchronously using libuv threadpool calls.
---@param path string
---@param cb fun(ok: boolean, err?: string)
local function remove_recursive_async(path, cb)
  local norm = fs.normalize(path)
  uv.fs_lstat(norm, sched(function(lerr, lstat)
    if lerr or not lstat then
      -- Already absent
      return cb(true)
    end
    if lstat.type ~= "directory" then
      uv.fs_unlink(norm, sched(function(uerr)
        if uerr then
          return cb(false, uerr)
        end
        return cb(true)
      end))
      return
    end

    uv.fs_scandir(norm, sched(function(serr, handle)
      if serr or not handle then
        return cb(false, serr or ("Failed to scan: " .. norm))
      end
      local names = {}
      while true do
        local name = uv.fs_scandir_next(handle)
        if not name then
          break
        end
        names[#names + 1] = name
      end

      local idx = 0
      local function next_child()
        idx = idx + 1
        if idx > #names then
          uv.fs_rmdir(norm, sched(function(rerr)
            if rerr then
              return cb(false, rerr)
            end
            return cb(true)
          end))
          return
        end
        remove_recursive_async(fs.join(norm, names[idx]), function(ok, err)
          if not ok then
            return cb(false, err)
          end
          next_child()
        end)
      end
      next_child()
    end))
  end))
end

--- Collect all copy steps (dirs, files, symlinks) for `src -> dst` asynchronously.
---@param src string
---@param dst string
---@param steps table[]
---@param cb fun(ok: boolean, err?: string)
local function collect_copy_steps(src, dst, steps, cb)
  local norm_src = fs.normalize(src)
  local norm_dst = fs.normalize(dst)
  if norm_src == norm_dst then
    return cb(false, "Source and destination are the same: " .. norm_src)
  end

  uv.fs_lstat(norm_src, sched(function(lerr, lstat)
    if lerr or not lstat then
      return cb(false, "Source does not exist: " .. norm_src)
    end
    if lstat.type == "directory" then
      if fs.is_subpath(norm_src, norm_dst) then
        return cb(false, "Cannot copy directory into itself: " .. norm_src)
      end
      steps[#steps + 1] = { kind = "dir", dst = norm_dst }
      uv.fs_scandir(norm_src, sched(function(serr, handle)
        if serr or not handle then
          return cb(false, serr or ("Failed to scan: " .. norm_src))
        end
        local names = {}
        while true do
          local name = uv.fs_scandir_next(handle)
          if not name then
            break
          end
          names[#names + 1] = name
        end
        local idx = 0
        local function next_child()
          idx = idx + 1
          if idx > #names then
            return cb(true)
          end
          collect_copy_steps(fs.join(norm_src, names[idx]), fs.join(norm_dst, names[idx]), steps, function(ok, err)
            if not ok then
              return cb(false, err)
            end
            next_child()
          end)
        end
        next_child()
      end))
      return
    end

    if lstat.type == "link" then
      uv.fs_stat(norm_src, sched(function(serr, st)
        local is_dir_link = (not serr and st ~= nil and st.type == "directory")
        steps[#steps + 1] = { kind = "link", src = norm_src, dst = norm_dst, is_dir_link = is_dir_link }
        return cb(true)
      end))
      return
    end

    steps[#steps + 1] = { kind = "file", src = norm_src, dst = norm_dst }
    return cb(true)
  end))
end

---@param dir string
---@param cb fun(ok: boolean, err?: string)
local function ensure_dir_async(dir, cb)
  local ok, err = fs.mkdir(dir)
  cb(ok, err)
end

---@param src string
---@param dst string
---@param on_unit fun(done_delta: integer, total_delta: integer)
---@param cb fun(ok: boolean, err?: string)
local function copy_entry_async(src, dst, on_unit, cb)
  local steps = {}
  collect_copy_steps(src, dst, steps, function(ok, err)
    if not ok then
      return cb(false, err)
    end
    -- Replace the placeholder unit (1) with the actual step count
    local extra = math.max(0, #steps - 1)
    if extra > 0 then
      on_unit(0, extra)
    end

    local idx = 0
    local function run_step()
      idx = idx + 1
      if idx > #steps then
        if #steps == 0 then
          on_unit(1, 0)
        end
        return cb(true)
      end
      local st = steps[idx]
      if st.kind == "dir" then
        ensure_dir_async(st.dst, function(mok, merr)
          if not mok then
            return cb(false, merr)
          end
          on_unit(1, 0)
          run_step()
        end)
      elseif st.kind == "link" then
        local parent = fs.dirname(st.dst)
        ensure_dir_async(parent, function(mok, merr)
          if not mok then
            return cb(false, merr)
          end
          uv.fs_readlink(st.src, sched(function(rerr, target)
            if rerr or not target then
              return cb(false, rerr or ("Failed to readlink: " .. st.src))
            end
            uv.fs_unlink(st.dst, sched(function()
              local on_symlink = sched(function(serr)
                if serr then
                  return cb(false, serr)
                end
                on_unit(1, 0)
                run_step()
              end)
              if st.is_dir_link then
                uv.fs_symlink(target, st.dst, { dir = true }, on_symlink)
              else
                uv.fs_symlink(target, st.dst, on_symlink)
              end
            end))
          end))
        end)
      else
        local parent = fs.dirname(st.dst)
        ensure_dir_async(parent, function(mok, merr)
          if not mok then
            return cb(false, merr)
          end
          uv.fs_copyfile(st.src, st.dst, sched(function(cerr)
            if cerr then
              return cb(false, cerr)
            end
            on_unit(1, 0)
            run_step()
          end))
        end)
      end
    end
    run_step()
  end)
end

---@param src string
---@param dst string
---@param on_unit fun(done_delta: integer, total_delta: integer)
---@param cb fun(ok: boolean, err?: string)
local function move_entry_async(src, dst, on_unit, cb)
  local norm_src = fs.normalize(src)
  local norm_dst = fs.normalize(dst)
  if norm_src == norm_dst then
    on_unit(1, 0)
    return cb(true)
  end
  uv.fs_lstat(norm_src, sched(function(lerr, lstat)
    if lerr or not lstat then
      return cb(false, "Source does not exist: " .. norm_src)
    end
    if lstat.type == "directory" and fs.is_subpath(norm_src, norm_dst) then
      return cb(false, "Cannot move directory into itself: " .. norm_src)
    end

    local parent = fs.dirname(norm_dst)
    ensure_dir_async(parent, function(mok, merr)
      if not mok then
        return cb(false, merr)
      end
      uv.fs_rename(norm_src, norm_dst, sched(function(rerr)
        if not rerr then
          on_unit(1, 0)
          return cb(true)
        end
        -- Cross-device fallback: async copy -> only delete src if copy succeeded
        copy_entry_async(norm_src, norm_dst, on_unit, function(cok, cerr)
          if not cok then
            return cb(false, cerr)
          end
          remove_recursive_async(norm_src, cb)
        end)
      end))
    end)
  end))
end

local pump

---@param job LuafxJob
local function run_job(job)
  local state = {
    mode = job.mode,
    done = 0,
    total = #job.ops,
    done_count = 0,
    errors = {},
    last_dst = nil,
  }
  current = state

  local last_notify = 0
  local function emit_progress(force)
    if not job.on_progress then
      return
    end
    local now = uv.hrtime()
    if not force and (now - last_notify) < 60 * 1e6 then
      return
    end
    last_notify = now
    local snap = M.status()
    if snap then
      vim.schedule(function()
        job.on_progress(snap)
      end)
    end
  end

  local function on_unit(done_delta, total_delta)
    state.done = state.done + done_delta
    state.total = state.total + total_delta
    emit_progress(false)
  end

  emit_progress(true)

  local function finish_job()
    local result = {
      done_count = state.done_count,
      errors = state.errors,
      last_dst = state.last_dst,
    }
    current = nil
    if job.on_done then
      pcall(job.on_done, result)
    end
    pump()
  end

  if job.mode == "trash" then
    local paths = {}
    for _, op in ipairs(job.ops) do
      paths[#paths + 1] = op.src
    end
    fs.move_to_trash_batch_async(paths, {
      trash_command = job.trash_command,
      move_async = function(src, dst, mcb)
        move_entry_async(src, dst, function() end, mcb)
      end,
      on_item_done = function(delta)
        on_unit(delta, 0)
      end,
    }, function(done_count, errs)
      state.done_count = done_count
      state.errors = errs or {}
      finish_job()
    end)
    return
  end

  local idx = 0
  local function next_op()
    idx = idx + 1
    if idx > #job.ops then
      return finish_job()
    end

    local op = job.ops[idx]
    if job.mode == "delete" then
      remove_recursive_async(op.src, function(ok, err)
        if ok then
          state.done_count = state.done_count + 1
        else
          state.errors[#state.errors + 1] = err or ("Failed to delete: " .. op.src)
        end
        on_unit(1, 0)
        next_op()
      end)
      return
    end

    local function do_transfer()
      local fn_transfer = job.mode == "copy" and copy_entry_async or move_entry_async
      fn_transfer(op.src, op.dst, on_unit, function(ok, err)
        if ok then
          state.done_count = state.done_count + 1
          state.last_dst = op.dst
        else
          state.errors[#state.errors + 1] = err or ("Failed to " .. job.mode .. ": " .. op.src)
        end
        next_op()
      end)
    end

    if op.overwrite then
      remove_recursive_async(op.dst, function(ok, err)
        if not ok then
          state.errors[#state.errors + 1] = err or ("Failed to overwrite: " .. op.dst)
          next_op()
          return
        end
        do_transfer()
      end)
    else
      do_transfer()
    end
  end

  next_op()
end

pump = function()
  if current ~= nil or #queue == 0 then
    return
  end
  local next_job = table.remove(queue, 1)
  run_job(next_job)
end

---@param job LuafxJob
function M.enqueue(job)
  install_leave_guard()
  queue[#queue + 1] = job
  pump()
end

---@return boolean
function M.is_busy()
  return current ~= nil or #queue > 0
end

---@return { mode: "copy"|"move"|"trash"|"delete", done: integer, total: integer, queued: integer }?
function M.status()
  if not current then
    return nil
  end
  return {
    mode = current.mode,
    done = current.done,
    total = current.total,
    queued = #queue,
  }
end

--- Wait until all queued/running jobs complete (used on VimLeavePre and in tests).
---@param timeout_ms? integer
---@return boolean
function M.wait(timeout_ms)
  return vim.wait(timeout_ms or 10000, function()
    return current == nil and #queue == 0
  end, 15)
end

return M
