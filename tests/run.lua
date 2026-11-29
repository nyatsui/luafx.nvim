-- Zero-dependency headless Neovim test runner for luafx.nvim
-- Usage: nvim --headless -u NONE --cmd "set rtp+=." -l tests/run.lua [spec_file...]

local M = {}

local passed = 0
local failed = 0
local errors = {}
local current_suite = ""

local function deepcopy_str(v)
  return vim.inspect(v)
end

local assert_mod = {}

function assert_mod.is_true(val, msg)
  if val ~= true then
    error((msg or "Expected true") .. " (got: " .. deepcopy_str(val) .. ")", 2)
  end
end

function assert_mod.is_false(val, msg)
  if val ~= false then
    error((msg or "Expected false") .. " (got: " .. deepcopy_str(val) .. ")", 2)
  end
end

function assert_mod.is_truthy(val, msg)
  if not val then
    error((msg or "Expected truthy") .. " (got: " .. deepcopy_str(val) .. ")", 2)
  end
end

function assert_mod.is_nil(val, msg)
  if val ~= nil then
    error((msg or "Expected nil") .. " (got: " .. deepcopy_str(val) .. ")", 2)
  end
end

function assert_mod.equals(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        msg or "Values are not equal",
        deepcopy_str(expected),
        deepcopy_str(actual)
      ),
      2
    )
  end
end

function assert_mod.contains(haystack, needle, msg)
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error(
      string.format("%s\n  expected substring: %s\n  in: %s", msg or "Substring not found", tostring(needle), tostring(haystack)),
      2
    )
  end
end

_G.T = {
  assert = assert_mod,
  describe = function(name, fn)
    local prev = current_suite
    current_suite = prev == "" and name or (prev .. " > " .. name)
    fn()
    current_suite = prev
  end,
  it = function(name, fn)
    local full = current_suite .. " :: " .. name
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
      passed = passed + 1
      io.write("  PASS  " .. full .. "\n")
    else
      failed = failed + 1
      errors[#errors + 1] = { name = full, err = err }
      io.write("  FAIL  " .. full .. "\n")
    end
  end,
}

-- テストファイル一覧を収集
local files = {}
if #arg > 0 then
  for _, a in ipairs(arg) do
    files[#files + 1] = a
  end
else
  local found = vim.fn.glob("tests/*_spec.lua", false, true)
  table.sort(found)
  files = found
end

for _, f in ipairs(files) do
  io.write("== Running " .. f .. " ==\n")
  dofile(f)
end

io.write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
  io.write("\nFailures:\n")
  for _, e in ipairs(errors) do
    io.write("\n--- " .. e.name .. " ---\n" .. e.err .. "\n")
  end
  os.exit(1)
end
os.exit(0)
