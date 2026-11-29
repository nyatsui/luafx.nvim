if vim.g.loaded_luafx then
  return
end
vim.g.loaded_luafx = true

---@param args string[]
---@return table
local function parse_cmd_args(args)
  local opts = {}
  for _, tok in ipairs(args) do
    local k, v = tok:match("^([%w_%-]+)=(.*)$")
    if k then
      local key = k:gsub("^%-+", ""):gsub("%-", "_")
      if v == "true" then
        opts[key] = true
      elseif v == "false" then
        opts[key] = false
      elseif tonumber(v) then
        opts[key] = tonumber(v)
      else
        opts[key] = v
      end
    elseif tok == "-listed" or tok == "--listed" then
      opts.listed = true
    elseif tok == "-resume" or tok == "--resume" then
      opts.resume = true
    elseif tok == "-no-resume" or tok == "--no-resume" then
      opts.resume = false
    elseif not vim.startswith(tok, "-") then
      opts.path = tok
    end
  end
  return opts
end

vim.api.nvim_create_user_command("Luafx", function(cmd_opts)
  local opts = parse_cmd_args(cmd_opts.fargs)
  require("luafx").open(opts)
end, {
  nargs = "*",
  complete = "dir",
  desc = "Open luafx file explorer",
})
