local luafx = require("luafx")
local actions = require("luafx.actions")
local fs = require("luafx.fs")
local A = T.assert

local function make_fixture()
  local root = fs.normalize(vim.fn.tempname())
  assert(vim.fn.mkdir(root, "p") == 1)
  fs.mkdir(fs.join(root, "sub"))
  fs.touch(fs.join(root, "sub", "child.lua"))
  fs.touch(fs.join(root, "one.txt"))
  fs.touch(fs.join(root, "two.txt"))
  fs.touch(fs.join(root, ".dotfile"))
  return root
end

local function with_inputs(queue, fn)
  local orig = actions._input
  local idx = 0
  actions._input = function()
    idx = idx + 1
    return queue[idx] or ""
  end
  local ok, err = pcall(fn)
  actions._input = orig
  if not ok then
    error(err)
  end
end

local function with_chars(queue, fn)
  local orig = actions._getchar
  local idx = 0
  actions._getchar = function()
    idx = idx + 1
    return queue[idx] or ""
  end
  local ok, err = pcall(fn)
  actions._getchar = orig
  if not ok then
    error(err)
  end
end

T.describe("luafx.actions & view", function()
  T.it("opens full view, navigates directories, expands trees, and toggles columns", function()
    local root = make_fixture()
    luafx.setup({ columns = { "mark", "indent", "icon", "filename" } })

    local view = luafx.open({ path = root, buffer_name = "test_nav", resume = false })
    A.equals("luafx", vim.bo[view.bufnr].filetype)
    A.equals(2, view:get_cursor_row())
    A.is_true(luafx.is_directory())
    A.equals("sub", luafx.get_item().name)

    -- Toggle tree expand with open_or_close_tree
    luafx.action("open_or_close_tree")
    A.equals(5, #view.tree.items)
    A.equals("child.lua", view.tree.items[3].name)
    luafx.action("open_or_close_tree")
    A.equals(4, #view.tree.items)

    -- Enter sub with open_directory, then return to parent with cd("..")
    luafx.action("open_directory")
    A.equals(fs.join(root, "sub"), view.tree.root)
    A.equals("child.lua", luafx.get_item().name)

    luafx.action("cd", { ".." })
    A.equals(root, view.tree.root)
    A.equals("sub", luafx.get_item().name) -- restored cursor onto sub!

    -- Toggle columns to include type:size:time and back
    luafx.action("toggle_columns", "mark:indent:icon:filename:type:size:time")
    A.equals(7, #view.columns)
    local line2 = vim.api.nvim_buf_get_lines(view.bufnr, 1, 2, false)[1]
    A.contains(line2, "dir")
    luafx.action("toggle_columns", "mark:indent:icon:filename:type:size:time")
    A.equals(4, #view.columns)

    -- Toggle ignored files
    luafx.action("toggle_ignored_files")
    A.is_truthy(view.tree:find_row(fs.join(root, ".dotfile")))

    luafx.action("quit")
    vim.cmd("bwipeout! " .. view.bufnr)
    fs.remove_recursive(root)
  end)

  T.it("supports select+move, copy/move/paste across two panes, rename, new files, yank, and trash", function()
    local root = make_fixture()
    local trash_bin = fs.normalize(vim.fn.tempname())
    assert(vim.fn.mkdir(trash_bin, "p") == 1)

    luafx.setup({
      trash_command = function(path)
        return fs.move_entry(path, fs.join(trash_bin, fs.basename(path)))
      end,
    })

    local pane1 = luafx.open({ path = root, buffer_name = "pane1", resume = false })

    -- Select one.txt (row 3) with move=1, then two.txt (row 4)
    pane1:set_cursor_row(3)
    luafx.action("toggle_select", { move = 1 })
    A.equals(4, pane1:get_cursor_row())
    luafx.action("toggle_select", { move = 1 })
    A.equals(2, #pane1.tree:get_targets(1))

    -- Copy both selected files
    luafx.action("copy")
    A.equals("copy", actions.clipboard.mode)
    A.equals(2, #actions.clipboard.paths)

    -- Open second pane inside sub/ and paste
    local pane2 = luafx.open({ path = fs.join(root, "sub"), split = "vertical", buffer_name = "pane2", resume = false })
    luafx.action("paste")
    A.is_true(luafx.jobs.wait(5000), "Expected async copy to complete")
    A.is_true(fs.exists(fs.join(root, "sub", "one.txt")))
    A.is_true(fs.exists(fs.join(root, "sub", "two.txt")))

    -- New file, new directory, new_multiple_files
    with_inputs({ "created.lua" }, function()
      luafx.action("new_file")
    end)
    A.is_true(fs.exists(fs.join(root, "sub", "created.lua")))

    with_inputs({ "newdir" }, function()
      luafx.action("new_directory")
    end)
    A.is_true(fs.is_dir(fs.join(root, "sub", "newdir")))

    with_inputs({ "multi1.txt multi2/ multi3.lua" }, function()
      luafx.action("new_multiple_files")
    end)
    A.is_true(fs.exists(fs.join(root, "sub", "multi1.txt")))
    A.is_true(fs.is_dir(fs.join(root, "sub", "multi2")))
    A.is_true(fs.exists(fs.join(root, "sub", "multi3.lua")))

    -- Rename multi1.txt -> renamed.txt
    pane2:set_cursor_row(pane2.tree:find_row(fs.join(root, "sub", "multi1.txt")))
    with_inputs({ "renamed.txt" }, function()
      luafx.action("rename")
    end)
    A.is_false(fs.exists(fs.join(root, "sub", "multi1.txt")))
    A.is_true(fs.exists(fs.join(root, "sub", "renamed.txt")))

    -- Yank filename (:t) and full path
    luafx.action("yank_path", ":t")
    A.equals("renamed.txt", vim.fn.getreg('"'))
    luafx.action("yank_path")
    A.equals(fs.join(root, "sub", "renamed.txt"), vim.fn.getreg('"'))

    -- Trash renamed.txt with single-key confirm ('n' cancels, 'y' confirms without Enter)
    with_chars({ "n" }, function()
      luafx.action("remove_trash")
    end)
    A.is_true(fs.exists(fs.join(root, "sub", "renamed.txt")))

    with_chars({ "y" }, function()
      luafx.action("remove_trash")
    end)
    A.is_true(luafx.jobs.wait(5000), "Expected async trash to complete")
    A.is_false(fs.exists(fs.join(root, "sub", "renamed.txt")))
    A.is_true(fs.exists(fs.join(trash_bin, "renamed.txt")))

    -- Paste collision: (c)ancel, (r)ename, and (o)verwrite
    pane2:set_cursor_row(pane2.tree:find_row(fs.join(root, "sub", "one.txt")))
    luafx.action("copy")
    -- 1) Cancel with 'c'
    with_chars({ "c" }, function()
      luafx.action("paste")
    end)
    A.is_false(fs.exists(fs.join(root, "sub", "one_copy.txt")))

    -- 2) Rename with 'r' -> "two.txt" (collides) -> 'r' -> "one_copy.txt" (succeeds)
    with_chars({ "r", "r" }, function()
      with_inputs({ "two.txt", "one_copy.txt" }, function()
        luafx.action("paste")
      end)
    end)
    A.is_true(luafx.jobs.wait(5000), "Expected async rename-copy to complete")
    A.is_true(fs.exists(fs.join(root, "sub", "one_copy.txt")))
    A.is_true(fs.exists(fs.join(root, "sub", "one.txt")))

    -- 3) Overwrite cross-dir with 'o'
    local fd_src = assert(vim.uv.fs_open(fs.join(root, "one.txt"), "w", 420))
    vim.uv.fs_write(fd_src, "UPDATED_CONTENT")
    vim.uv.fs_close(fd_src)
    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane1.bufnr))
    pane1:set_cursor_row(pane1.tree:find_row(fs.join(root, "one.txt")))
    luafx.action("copy")
    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane2.bufnr))
    with_chars({ "o" }, function()
      luafx.action("paste")
    end)
    A.is_true(luafx.jobs.wait(5000), "Expected async overwrite-copy to complete")
    local fd_chk = assert(vim.uv.fs_open(fs.join(root, "sub", "one.txt"), "r", 438))
    local st_chk = assert(vim.uv.fs_fstat(fd_chk))
    local content = vim.uv.fs_read(fd_chk, st_chk.size, 0)
    vim.uv.fs_close(fd_chk)
    A.equals("UPDATED_CONTENT", content)

    -- Symlink display toggle (default OFF -> plain name; ON -> shows " -> target")
    -- Windows runners without Developer Mode may disallow fs_symlink (EPERM); skip symlink check if unsupported.
    local link_path = fs.join(root, "sub_link")
    local sym_ok = vim.uv.fs_symlink(fs.join(root, "sub"), link_path, { dir = true })
    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane1.bufnr))
    if sym_ok then
      luafx.action("redraw")
      local link_row = pane1.tree:find_row(link_path)
      A.is_truthy(link_row)
      local line_off = vim.api.nvim_buf_get_lines(pane1.bufnr, link_row - 1, link_row, false)[1]
      A.is_nil(line_off:find("->", 1, true), "Symlink target should be hidden by default")
      luafx.action("toggle_symlink_target")
      local line_on = vim.api.nvim_buf_get_lines(pane1.bufnr, link_row - 1, link_row, false)[1]
      A.contains(line_on, "-> ")
      luafx.action("toggle_symlink_target")
    end

    -- Async directory size when size column is toggled on
    luafx.action("toggle_columns", "mark:indent:icon:filename:type:size:time")
    local ok_wait = vim.wait(10000, function()
      return pane1.tree.dir_sizes[fs.join(root, "sub")] ~= nil
    end, 30)
    A.is_true(ok_wait, "Expected async dir_size to complete")
    vim.wait(100) -- let debounced redraw flush
    local sub_row = pane1.tree:find_row(fs.join(root, "sub"))
    local sub_line = vim.api.nvim_buf_get_lines(pane1.bufnr, sub_row - 1, sub_row, false)[1]
    A.is_nil(sub_line:find("...", 1, true), "Directory size should replace placeholder")
    luafx.action("toggle_columns", "mark:indent:icon:filename:type:size:time")
    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane2.bufnr))

    -- Sort action: interactive 's' (size desc), 'r' (reverse -> asc), and programmatic "filename"
    local fd_big = assert(vim.uv.fs_open(fs.join(root, "sub", "two.txt"), "w", 420))
    vim.uv.fs_write(fd_big, "0123456789abcdef")
    vim.uv.fs_close(fd_big)
    with_chars({ "s" }, function()
      luafx.action("sort")
    end)
    A.equals("size", pane2.tree.sort)
    A.equals("desc", pane2.tree.sort_order)
    local root_line = vim.api.nvim_buf_get_lines(pane2.bufnr, 0, 1, false)[1]
    A.contains(root_line, "[size ↓]")

    with_chars({ "r" }, function()
      luafx.action("sort")
    end)
    A.equals("asc", pane2.tree.sort_order)

    luafx.action("sort", { by = "filename", order = "asc" })
    A.equals("filename", pane2.tree.sort)
    A.equals("asc", pane2.tree.sort_order)

    -- Move child.lua back up to root via pane1
    pane2:set_cursor_row(pane2.tree:find_row(fs.join(root, "sub", "child.lua")))
    luafx.action("move")
    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane1.bufnr))
    pane1:set_cursor_row(3)
    luafx.action("paste")
    A.is_true(luafx.jobs.wait(5000), "Expected async move to complete")
    A.is_false(fs.exists(fs.join(root, "sub", "child.lua")))
    A.is_true(fs.exists(fs.join(root, "child.lua")))

    -- Clean up
    vim.cmd("bwipeout! " .. pane2.bufnr)
    vim.cmd("bwipeout! " .. pane1.bufnr)
    fs.remove_recursive(root)
    fs.remove_recursive(trash_bin)
  end)

  T.it("keeps separate instances per tabpage and respects tab-local :tcd even after closing earlier tabs", function()
    local orig_cwd = vim.fn.getcwd()
    local root1 = make_fixture()
    local root2 = make_fixture()
    local ok, err = pcall(function()
      luafx.setup({})

      vim.cmd("tcd " .. vim.fn.fnameescape(root1))
      local v1 = luafx.open({ resume = true })
      A.equals(fs.normalize(vim.uv.fs_realpath(root1) or root1), fs.normalize(vim.uv.fs_realpath(v1.tree.root) or v1.tree.root))

      -- Open Tab 2 with its own :tcd
      vim.cmd("tabnew")
      vim.cmd("tcd " .. vim.fn.fnameescape(root2))
      local v2 = luafx.open({ resume = true })
      A.equals(fs.normalize(vim.uv.fs_realpath(root2) or root2), fs.normalize(vim.uv.fs_realpath(v2.tree.root) or v2.tree.root))
      A.is_true(v1.bufnr ~= v2.bufnr, "Tab 2 should have its own luafx buffer")

      -- Close Tab 1 so Tab 2 becomes tabpagenr() == 1; reopening should still resume v2 (root2), NOT v1!
      vim.cmd("tabfirst | tabclose")
      luafx.action("quit")
      local v2_resumed = luafx.open({ resume = true })
      A.equals(v2.bufnr, v2_resumed.bufnr)
      A.equals(v2.tree.root, v2_resumed.tree.root)

      vim.cmd("bwipeout! " .. v2.bufnr)
      vim.cmd("bwipeout! " .. v1.bufnr)
    end)
    vim.cmd("tcd " .. vim.fn.fnameescape(orig_cwd))
    fs.remove_recursive(root1)
    fs.remove_recursive(root2)
    if not ok then
      error(err)
    end
  end)

  T.it("quit in split='no' restores previous buffer & window options without closing the panel", function()
    local root = make_fixture()
    luafx.setup({})

    -- Open two editor panels side-by-side
    vim.cmd("only")
    vim.cmd("edit " .. vim.fn.fnameescape(fs.join(root, "one.txt")))
    local left_buf = vim.api.nvim_get_current_buf()
    vim.cmd("vsplit " .. vim.fn.fnameescape(fs.join(root, "two.txt")))
    local right_win = vim.api.nvim_get_current_win()
    local right_buf = vim.api.nvim_get_current_buf()
    vim.wo[right_win].number = true
    A.equals(2, #vim.api.nvim_tabpage_list_wins(0))

    -- Launch full luafx (split = "no") in the right panel
    local v = luafx.open({ path = root, split = "no", buffer_name = "panel_quit_test", resume = false })
    A.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    A.equals(v.bufnr, vim.api.nvim_get_current_buf())

    -- Quit should keep both panels open and restore right_buf + number option
    luafx.action("quit")
    A.equals(2, #vim.api.nvim_tabpage_list_wins(0), "Both panels must remain open")
    A.equals(right_win, vim.api.nvim_get_current_win())
    A.equals(right_buf, vim.api.nvim_get_current_buf())
    A.is_true(vim.wo[right_win].number, "Original window options should be restored")

    -- Sidebar (split = "vertical") quit SHOULD still close the sidebar window
    local sb = luafx.open({ path = root, split = "vertical", buffer_name = "sidebar_quit_test", resume = false })
    A.equals(3, #vim.api.nvim_tabpage_list_wins(0))
    luafx.action("quit")
    A.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    A.equals(right_buf, vim.api.nvim_get_current_buf())

    vim.cmd("only")
    vim.cmd("bwipeout! " .. sb.bufnr)
    vim.cmd("bwipeout! " .. v.bufnr)
    vim.cmd("bwipeout! " .. right_buf)
    vim.cmd("bwipeout! " .. left_buf)
    fs.remove_recursive(root)
  end)

  T.it("supports async recursive copy, serial queue, cancel-safe conflicts, and sync fallback", function()
    local root = make_fixture()
    local src_dir = fs.join(root, "src_tree")
    local dst_dir = fs.join(root, "dst_tree")
    fs.mkdir(fs.join(src_dir, "deep"))
    fs.mkdir(dst_dir)

    local function write_text(path, text)
      local fd = assert(vim.uv.fs_open(path, "w", 420))
      vim.uv.fs_write(fd, text)
      vim.uv.fs_close(fd)
    end
    local function read_text(path)
      local fd = assert(vim.uv.fs_open(path, "r", 438))
      local st = assert(vim.uv.fs_fstat(fd))
      local data = vim.uv.fs_read(fd, st.size, 0)
      vim.uv.fs_close(fd)
      return data
    end

    write_text(fs.join(src_dir, "a.txt"), "ALPHA")
    write_text(fs.join(src_dir, "deep", "b.txt"), "BETA")

    luafx.setup({ async_paste = true })
    local pane1 = luafx.open({ path = root, buffer_name = "async_p1", resume = false })
    local pane2 = luafx.open({ path = dst_dir, split = "vertical", buffer_name = "async_p2", resume = false })

    -- 1) Recursive directory async copy + root progress badge + auto-refresh
    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane1.bufnr))
    pane1:set_cursor_row(pane1.tree:find_row(src_dir))
    luafx.action("copy")

    vim.api.nvim_set_current_win(vim.fn.bufwinid(pane2.bufnr))
    luafx.action("paste")
    A.is_true(luafx.jobs.is_busy(), "Job should be active immediately after async paste")
    local badge_line = vim.api.nvim_buf_get_lines(pane2.bufnr, 0, 1, false)[1]
    A.contains(badge_line, "[copying ")

    -- 2) Serial queueing: enqueue a second paste while first is running
    actions.clipboard = { mode = "copy", paths = { fs.join(root, "one.txt") } }
    luafx.action("paste")
    A.is_true(luafx.jobs.wait(5000), "Expected both queued async jobs to complete")
    A.is_false(luafx.jobs.is_busy())
    A.equals("ALPHA", read_text(fs.join(dst_dir, "src_tree", "a.txt")))
    A.equals("BETA", read_text(fs.join(dst_dir, "src_tree", "deep", "b.txt")))
    A.is_true(fs.exists(fs.join(dst_dir, "one.txt")))
    A.is_truthy(pane2.tree:find_row(fs.join(dst_dir, "src_tree")), "View should auto-refresh after async copy")
    local done_line = vim.api.nvim_buf_get_lines(pane2.bufnr, 0, 1, false)[1]
    A.is_nil(done_line:find("[copying ", 1, true), "Progress badge should clear after completion")

    -- 3) Cancel-safe conflict batch: answer 'o' for first file, then 'c' for second -> first file stays untouched!
    write_text(fs.join(root, "one.txt"), "NEW_ONE")
    write_text(fs.join(dst_dir, "one.txt"), "KEEP_OLD_ONE")
    write_text(fs.join(dst_dir, "two.txt"), "KEEP_OLD_TWO")
    actions.clipboard = { mode = "copy", paths = { fs.join(root, "one.txt"), fs.join(root, "two.txt") } }
    with_chars({ "o", "c" }, function()
      luafx.action("paste")
    end)
    A.is_false(luafx.jobs.is_busy(), "Cancelled paste should not enqueue any job")
    A.equals("KEEP_OLD_ONE", read_text(fs.join(dst_dir, "one.txt")))
    A.equals("KEEP_OLD_TWO", read_text(fs.join(dst_dir, "two.txt")))

    -- 4) Synchronous fallback when async_paste = false
    luafx.setup({ async_paste = false })
    actions.clipboard = { mode = "copy", paths = { fs.join(root, "two.txt") } }
    with_chars({ "r" }, function()
      with_inputs({ "sync_two.txt" }, function()
        luafx.action("paste")
      end)
    end)
    A.is_false(luafx.jobs.is_busy())
    A.is_true(fs.exists(fs.join(dst_dir, "sync_two.txt")))

    -- Restore default config
    luafx.setup({ async_paste = true })
    vim.cmd("only")
    vim.cmd("bwipeout! " .. pane2.bufnr)
    vim.cmd("bwipeout! " .. pane1.bufnr)
    fs.remove_recursive(root)
  end)

  T.it("runs remove_trash and remove asynchronously without blocking the UI", function()
    local root = make_fixture()
    local trash_bin = fs.join(root, ".test_trash")
    fs.mkdir(trash_bin)
    local deep_dir = fs.join(root, "to_delete")
    fs.mkdir(fs.join(deep_dir, "nested"))
    fs.touch(fs.join(deep_dir, "nested", "leaf.txt"))
    fs.touch(fs.join(root, "trash_a.txt"))
    fs.touch(fs.join(root, "trash_b.txt"))

    luafx.setup({
      async_paste = true,
      trash_command = function(p)
        return fs.move_entry(p, fs.unique_path(trash_bin, fs.basename(p)))
      end,
    })

    local view = luafx.open({ path = root, buffer_name = "async_del", resume = false })

    -- 1) Multi-select async remove_trash shows [trashing ...] badge and runs via jobs queue
    view:set_cursor_row(view.tree:find_row(fs.join(root, "trash_a.txt")))
    luafx.action("toggle_select", { move = 0 })
    view:set_cursor_row(view.tree:find_row(fs.join(root, "trash_b.txt")))
    luafx.action("toggle_select", { move = 0 })
    with_chars({ "y" }, function()
      luafx.action("remove_trash")
    end)
    A.is_true(luafx.jobs.is_busy(), "Trash job should be active immediately without blocking")
    local trash_badge = vim.api.nvim_buf_get_lines(view.bufnr, 0, 1, false)[1]
    A.contains(trash_badge, "[trashing ")
    A.is_true(luafx.jobs.wait(5000), "Expected async trash job to complete")
    A.is_false(fs.exists(fs.join(root, "trash_a.txt")))
    A.is_false(fs.exists(fs.join(root, "trash_b.txt")))
    A.is_true(fs.exists(fs.join(trash_bin, "trash_a.txt")))
    A.is_true(fs.exists(fs.join(trash_bin, "trash_b.txt")))
    A.is_nil(view.tree:find_row(fs.join(root, "trash_a.txt")), "View should auto-refresh after async trash")

    -- 2) Async permanent recursive delete (`remove`) shows [deleting ...] badge and removes nested dir
    view:set_cursor_row(view.tree:find_row(deep_dir))
    with_chars({ "y" }, function()
      luafx.action("remove")
    end)
    A.is_true(luafx.jobs.is_busy(), "Delete job should be active immediately without blocking")
    local del_badge = vim.api.nvim_buf_get_lines(view.bufnr, 0, 1, false)[1]
    A.contains(del_badge, "[deleting ")
    A.is_true(luafx.jobs.wait(5000), "Expected async delete job to complete")
    A.is_false(fs.exists(deep_dir))
    A.is_nil(view.tree:find_row(deep_dir), "View should auto-refresh after async delete")

    -- 3) Synchronous fallback when async_paste = false
    luafx.setup({
      async_paste = false,
      trash_command = function(p)
        return fs.move_entry(p, fs.unique_path(trash_bin, fs.basename(p)))
      end,
    })
    fs.touch(fs.join(root, "sync_del.txt"))
    luafx.action("redraw")
    view:set_cursor_row(view.tree:find_row(fs.join(root, "sync_del.txt")))
    with_chars({ "y" }, function()
      luafx.action("remove_trash")
    end)
    A.is_false(luafx.jobs.is_busy())
    A.is_false(fs.exists(fs.join(root, "sync_del.txt")))
    A.is_true(fs.exists(fs.join(trash_bin, "sync_del.txt")))

    luafx.setup({ async_paste = true, trash_command = nil })
    vim.cmd("bwipeout! " .. view.bufnr)
    fs.remove_recursive(root)
  end)

  T.it("clears multi-selection after yank_path and uses lazy fast_stat for default columns", function()
    local root = make_fixture()
    luafx.setup({
      columns = { "mark", "indent", "icon", "filename" },
      sort = "filename",
    })
    local view = luafx.open({ path = root, buffer_name = "yank_fast", resume = false })
    A.is_true(view.tree.fast_stat, "Default filename-only view should use fast_stat")

    -- Select two files and yank their basenames -> selection must clear after yank
    local r1 = view.tree:find_row(fs.join(root, "one.txt"))
    local r2 = view.tree:find_row(fs.join(root, "two.txt"))
    view:set_cursor_row(r1)
    luafx.action("toggle_select", { move = 0 })
    view:set_cursor_row(r2)
    luafx.action("toggle_select", { move = 0 })
    A.is_truthy(next(view.tree.selected))

    luafx.action("yank_path", ":t")
    A.equals("one.txt\ntwo.txt", vim.fn.getreg('"'))
    A.is_nil(next(view.tree.selected), "Selection should be cleared after yank_path")
    local l1 = vim.api.nvim_buf_get_lines(view.bufnr, r1 - 1, r1, false)[1]
    A.is_nil(l1:find("^%*"), "Selected mark should disappear after yank_path")

    -- Toggling size/time columns disables fast_stat and refreshes real stats
    luafx.action("toggle_columns", "mark:indent:icon:filename:type:size:time")
    A.is_false(view.tree.fast_stat, "Showing size/time columns should load full stats")
    local one_item = view.tree:get_item(view.tree:find_row(fs.join(root, "one.txt")))
    A.is_true(one_item.stat_loaded)

    -- Toggling back re-enables fast_stat
    luafx.action("toggle_columns", "mark:indent:icon:filename:type:size:time")
    A.is_true(view.tree.fast_stat)

    vim.cmd("bwipeout! " .. view.bufnr)
    fs.remove_recursive(root)
  end)
end)
