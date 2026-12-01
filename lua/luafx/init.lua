local config = require("luafx.config")
local view_mod = require("luafx.view")
local actions = require("luafx.actions")
local jobs = require("luafx.jobs")

local M = {}

---@param opts? table
function M.setup(opts)
  config.setup(opts)
end

---@param opts? table
---@return LuafxView
function M.open(opts)
  return view_mod.open(opts)
end

---@param name string
---@param arg? any
function M.action(name, arg)
  local view = view_mod.get_by_buf()
  if not view then
    return
  end
  actions.run(view, name, arg)
end

---@return LuafxNode?
function M.get_item()
  local view = view_mod.get_by_buf()
  if not view then
    return nil
  end
  return view:get_current_item()
end

---@return boolean
function M.is_directory()
  local item = M.get_item()
  return item ~= nil and item.is_dir == true
end

---@return LuafxView?
function M.current_view()
  return view_mod.get_by_buf()
end

M.config = config
M.actions = actions
M.view = view_mod
M.jobs = jobs

return M
