local fs = require("luafx.fs")
local Tree = require("luafx.tree")
local A = T.assert

local function make_fixture()
  local root = fs.normalize(vim.fn.tempname())
  assert(vim.fn.mkdir(root, "p") == 1)
  fs.mkdir(fs.join(root, "dir_a"))
  fs.touch(fs.join(root, "dir_a", "inner.lua"))
  fs.touch(fs.join(root, "alpha.txt"))
  fs.touch(fs.join(root, "beta.txt"))
  fs.touch(fs.join(root, ".secret"))
  return root
end

T.describe("luafx.tree", function()
  T.it("builds flat item list with root on row 1 and expands subdirectories", function()
    local root = make_fixture()
    local tree = Tree.new(root)

    A.equals(4, #tree.items)
    A.is_true(tree.items[1].is_root)
    A.equals("dir_a", tree.items[2].name)
    A.equals("alpha.txt", tree.items[3].name)
    A.equals("beta.txt", tree.items[4].name)

    -- Expand dir_a
    tree:toggle_expand(fs.join(root, "dir_a"))
    A.equals(5, #tree.items)
    A.is_true(tree.items[2].opened)
    A.equals("inner.lua", tree.items[3].name)
    A.equals(2, tree.items[3].level)

    -- Collapse dir_a
    tree:toggle_expand(fs.join(root, "dir_a"))
    A.equals(4, #tree.items)

    fs.remove_recursive(root)
  end)

  T.it("toggles ignored files and selection states cleanly", function()
    local root = make_fixture()
    local tree = Tree.new(root)

    tree:toggle_ignored()
    A.equals(5, #tree.items)
    A.equals(".secret", tree.items[3].name)

    -- Select alpha.txt & beta.txt
    tree:toggle_select(fs.join(root, "alpha.txt"))
    tree:toggle_select(fs.join(root, "beta.txt"))
    local targets = tree:get_targets(2)
    A.equals(2, #targets)

    -- Toggle select all -> selects all 4 children; again -> clears all
    tree:toggle_select_all()
    A.equals(4, #tree:get_targets(1))
    tree:toggle_select_all()
    A.equals(0, #tree:get_targets(1)) -- row 1 is root, not selectable
    A.equals(1, #tree:get_targets(2)) -- cursor fallback to row 2

    -- Visual range select
    tree:toggle_select_range(3, 5)
    A.equals(3, #tree:get_targets(1))

    fs.remove_recursive(root)
  end)
end)
