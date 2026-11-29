local fs = require("luafx.fs")
local A = T.assert

local function make_tmp_dir()
  local dir = vim.fn.tempname()
  assert(vim.fn.mkdir(dir, "p") == 1)
  return fs.normalize(dir)
end

local function write_text(path, text)
  local ok, err = fs.touch(path)
  assert(ok, err)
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

T.describe("luafx.fs", function()
  T.it("normalizes and joins paths cleanly", function()
    local root = make_tmp_dir()
    local p = fs.join(root, "sub", "file.lua")
    A.equals(root .. "/sub/file.lua", p)
    A.equals(root .. "/sub", fs.dirname(p))
    A.equals("file.lua", fs.basename(p))
    A.is_true(fs.is_subpath(root, p))
    A.is_false(fs.is_subpath(p, root))
    fs.remove_recursive(root)
  end)

  T.it("scandir sorts directories first, case-insensitively, and filters hidden files", function()
    local root = make_tmp_dir()
    fs.mkdir(fs.join(root, "zeta_dir"))
    fs.mkdir(fs.join(root, "Alpha_dir"))
    fs.mkdir(fs.join(root, ".hidden_dir"))
    write_text(fs.join(root, "b.lua"), "b")
    write_text(fs.join(root, "A.lua"), "a")
    write_text(fs.join(root, ".env"), "SECRET=1")

    local visible = fs.scandir(root, { show_ignored = false })
    local names = vim.tbl_map(function(e) return e.name end, visible)
    A.equals({ "Alpha_dir", "zeta_dir", "A.lua", "b.lua" }, names)

    local all = fs.scandir(root, { show_ignored = true })
    local all_names = vim.tbl_map(function(e) return e.name end, all)
    A.equals({ ".hidden_dir", "Alpha_dir", "zeta_dir", ".env", "A.lua", "b.lua" }, all_names)

    fs.remove_recursive(root)
  end)

  T.it("copies files and directories recursively and rejects self-copy", function()
    local root = make_tmp_dir()
    local src_dir = fs.join(root, "src")
    write_text(fs.join(src_dir, "nested", "hello.txt"), "hello world")

    local dst_dir = fs.join(root, "dst")
    local ok, err = fs.copy_entry(src_dir, dst_dir)
    A.is_true(ok, err)
    A.equals("hello world", read_text(fs.join(dst_dir, "nested", "hello.txt")))

    local bad_ok = fs.copy_entry(src_dir, fs.join(src_dir, "inside"))
    A.is_false(bad_ok)

    fs.remove_recursive(root)
  end)

  T.it("moves files and directories and rejects moving dir into itself", function()
    local root = make_tmp_dir()
    local src = fs.join(root, "a.txt")
    local dst = fs.join(root, "sub", "b.txt")
    write_text(src, "moved content")

    local ok, err = fs.move_entry(src, dst)
    A.is_true(ok, err)
    A.is_false(fs.exists(src))
    A.equals("moved content", read_text(dst))

    local d = fs.join(root, "sub")
    local bad_ok = fs.move_entry(d, fs.join(d, "child"))
    A.is_false(bad_ok)

    fs.remove_recursive(root)
  end)

  T.it("moves items to trash via custom trash_command hook", function()
    local root = make_tmp_dir()
    local trash_bin = make_tmp_dir()
    local f = fs.join(root, "bye.txt")
    write_text(f, "bye")

    local ok, err = fs.move_to_trash(f, {
      trash_command = function(path)
        return fs.move_entry(path, fs.join(trash_bin, fs.basename(path)))
      end,
    })
    A.is_true(ok, err)
    A.is_false(fs.exists(f))
    A.is_true(fs.exists(fs.join(trash_bin, "bye.txt")))

    fs.remove_recursive(root)
    fs.remove_recursive(trash_bin)
  end)

  T.it("formats sizes and generates unique paths", function()
    local root = make_tmp_dir()
    write_text(fs.join(root, "dup.txt"), "1")
    A.equals(fs.join(root, "dup_1.txt"), fs.unique_path(root, "dup.txt"))
    A.equals("  512B", fs.format_size(512))
    A.equals("  2.0K", fs.format_size(2048))
    fs.remove_recursive(root)
  end)

  T.it("sorts by filename, type, size, and time in asc and desc order", function()
    local root = make_tmp_dir()
    fs.mkdir(fs.join(root, "dir_z"))
    local f_small = fs.join(root, "b.txt")
    local f_big = fs.join(root, "a.lua")
    local f_mid = fs.join(root, "c.md")
    write_text(f_small, "1") -- 1 byte
    write_text(f_mid, "12345") -- 5 bytes
    write_text(f_big, "1234567890") -- 10 bytes
    -- Set distinct mtimes
    vim.uv.fs_utime(f_small, 1000, 1000)
    vim.uv.fs_utime(f_mid, 2000, 2000)
    vim.uv.fs_utime(f_big, 3000, 3000)

    local function names(entries)
      return vim.tbl_map(function(e) return e.name end, entries)
    end

    -- filename desc (dirs still first)
    A.equals({ "dir_z", "c.md", "b.txt", "a.lua" }, names(fs.scandir(root, { sort = "filename", sort_order = "desc" })))
    -- size desc / asc
    A.equals({ "dir_z", "a.lua", "c.md", "b.txt" }, names(fs.scandir(root, { sort = "size", sort_order = "desc" })))
    A.equals({ "dir_z", "b.txt", "c.md", "a.lua" }, names(fs.scandir(root, { sort = "size", sort_order = "asc" })))
    -- time desc / asc
    A.equals({ "dir_z", "a.lua", "c.md", "b.txt" }, names(fs.scandir(root, { sort = "time", sort_order = "desc" })))
    A.equals({ "dir_z", "b.txt", "c.md", "a.lua" }, names(fs.scandir(root, { sort = "time", sort_order = "asc" })))
    -- type asc (lua < md < txt) / desc
    A.equals({ "dir_z", "a.lua", "c.md", "b.txt" }, names(fs.scandir(root, { sort = "type", sort_order = "asc" })))
    A.equals({ "dir_z", "b.txt", "c.md", "a.lua" }, names(fs.scandir(root, { sort = "type", sort_order = "desc" })))

    fs.remove_recursive(root)
  end)
end)
