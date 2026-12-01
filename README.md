# luafx.nvim

[![test](https://github.com/nyatsui/luafx.nvim/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/nyatsui/luafx.nvim/actions/workflows/test.yml)

A fast, zero-dependency, pure-Lua two-pane & tree file explorer for Neovim 0.11+, inspired by `defx.nvim`.

## Features

- **Zero external runtime dependencies**: pure Lua using Neovim built-in `vim.uv`, `vim.fs`, `vim.system`, and `vim.ui.open` (no Python, Deno, or Go required). Optional `nvim-web-devicons` support.
- **Cross-platform**: macOS, Linux, and Windows (including OS trash / Recycle Bin support).
- **Full-window, sidebar, and 2-pane workflows**:
  - Tab-scoped `resume` buffers (`full`, `vertical`, `horizontal`, `floating`)
  - Mark selection (`<Space>` + move, visual range, `*` select all)
  - Non-blocking asynchronous Copy / Move / Paste across panes via `vim.uv` serial job queue, with live header progress badge, `VimLeavePre` guard, and single-key conflict prompt (`(o)verwrite / (r)ename / (c)ancel / (s)kip`)
  - Single-key `y/N` confirmation for trash / delete
  - Recursive tree expand/collapse, directory navigation with cursor history
  - Toggleable columns (`mark:indent:icon:filename` ↔ `type:size:time`) with non-blocking asynchronous directory size calculation
  - Column sorting (`filename`, `type`, `size`, `time`, ascending / descending)
  - Toggleable symlink target display (`-> target`)
  - New file / directory / multiple files, rename, trash, system open, shell command execution, yank path, repeat action

## Installation (`lazy.nvim`)

```lua
{
  "nyatsui/luafx.nvim",
  dependencies = { "nvim-tree/nvim-web-devicons" }, -- optional
  config = function()
    local luafx = require("luafx")
    luafx.setup({
      column_config = {
        filename = { min_width = 80, max_width = 300 },
      },
    })
  end,
}
```

## Running Tests

Zero external test dependencies (runs directly with headless Neovim):

```sh
make test
```

## License

[MIT](LICENSE)

## Acknowledgements

This plugin is deeply inspired by [Shougo/defx.nvim](https://github.com/Shougo/defx.nvim). Many thanks to Shougo for designing such a thoughtful, fast, and ergonomic two-pane & tree file explorer workflow that shaped `luafx.nvim`.

