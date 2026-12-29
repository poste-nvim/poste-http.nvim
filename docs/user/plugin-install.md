# Poste HTTP Neovim Plugin

A Neovim plugin for executing HTTP requests from `.http` files.

**Standalone** — Requires `curl` and a C compiler (`cc`/`gcc`) on your system.

Parsers are compiled automatically on first `setup()` call. No build hooks needed.

## Installation

### Using [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  "poste-nvim/poste-http.nvim",
  dependencies = {
    "folke/snacks.nvim", -- optional: richer picker UI
  },
  config = function()
    require("poste-http").setup()
  end,
}
```

### Using [packer.nvim](https://github.com/wbthomason/packer.nvim)

```lua
use {
  "poste-nvim/poste-http.nvim",
  config = function()
    require("poste-http").setup()
  end,
}
```

### Using [vim-plug](https://github.com/junegunn/vim-plug)

```vim
Plug 'poste-nvim/poste-http.nvim'
```

Then add to your init.vim:
```vim
lua require("poste-http").setup()
```

Run `:PosteHttpBuildParsers` to recompile after an update.

## Usage

### Commands

- `:PosteHttpRun` - Execute the request at the current cursor position
- `:PosteHttpEnv` - Show the current environment
- `:PosteHttpEnv <name>` - Switch to the specified environment
- `:PosteHttpBuildParsers` - Compile or recompile tree-sitter parsers

### Keymaps (in .http files)

- `<CR>` - Run request at cursor
- `]]` - Jump to next request separator (`###`)
- `[[` - Jump to previous request separator (`###`)
- `gd` - Go to variable/request definition

### Response Buffer

- Responses open in a vertical split at half the editor width
- Press `q` in the response buffer to close it
- All normal Vim operations work (yank, visual select, search, etc.)

## Configuration

```lua
require("poste-http").setup({
  default_env = "dev", -- Default environment
  default_view = "body", -- Initial response tab: "body" or "verbose"
  split_direction = "vertical", -- "vertical" or "horizontal"
  result_window_ratio = 0.5, -- Response share of the split, restored on resize
  rerun_depends = true, -- Re-run `# @depends` deps on every execution (set false to use the session response cache, declared deps only)
})
```

## Requirements

- Neovim 0.11 or later (the bundled tree-sitter parsers use ABI 14)
- `curl` available in PATH
- C compiler (`cc` or `gcc`) — for tree-sitter parser compilation
- `grpcurl` / `websocat` — optional, for `GRPC` / `WEBSOCKET` requests
- [snacks.nvim](https://github.com/folke/snacks.nvim) — optional; without it the
  built-in float picker (`ui/picker.lua`) handles environment/variable selection

## License

MIT
