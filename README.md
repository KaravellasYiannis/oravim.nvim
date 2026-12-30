# oravim

Oracle-only Neovim plugin that runs SQL through `sqlplus`, renders results in an interactive aligned grid, has a built-in schema-aware completion engine, and browses the current schema from a lightweight drawer.

https://github.com/user-attachments/assets/e5bc309a-9ef2-4828-a4c0-2c57ae1f611c

## Features
- Interactive results grid powered by `sqlplus` CSV output (aligned columns, right-aligned numbers, `∅` NULLs, sticky `winbar` header, multi-result & `DESC` support, sorting, vertical row preview, TSV yank)
- Connection picker via `:OraConnect` (with optional configured connections supporting functions for secrets)
- Drawer UI for schema objects, open buffers, and saved queries
- Omnifunc / `blink.cmp` completion for tables, views, columns, packages, functions, and members
- Missing semicolon diagnostics in SQL/PLSQL buffers
- View function/procedure/package/type specs and bodies from the drawer
- Run full buffer or visual selection
- `:checkhealth oravim` for verifying Neovim and `sqlplus` setup

## Developer Notes
You can also use Oravim just for PL/SQL or query development without the UI: connect with `:OraConnect`, close the drawer, and keep the buffer open to use omnifunc or `blink.cmp` completions.

You may also want the companion `blink.cmp` source for PL/SQL keyword completion: https://github.com/KaravellasYiannis/blink-cmp-plsql.nvim

## UI

![Oravim screenshot](media/screenshot.png)

## Requirements
- Neovim 0.10+
- Oracle `sqlplus` 12.2+ available on your PATH (older versions work with `results.grid.enabled = false`)

Run `:checkhealth oravim` to verify your setup.

## Installation

### lazy.nvim
```lua
{
    "KaravellasYiannis/oravim.nvim",
    cmd = { "OraConnect", "OraToggle", "OraSave", "OraResultsSave" },
    keys = {
        { "<F8>", function() require("oravim").run() end, desc = "Oravim: run buffer" },
        { "<F8>", function() require("oravim").run({ selection = true }) end, mode = "x", desc = "Oravim: run selection" },
        { "<leader>oc", "<cmd>OraConnect<cr>", desc = "Oravim: connect" },
        { "<leader>ot", "<cmd>OraToggle<cr>", desc = "Oravim: toggle drawer" },
    },
    opts = {
        connections = {
            -- A function keeps passwords out of your dotfiles
            { name = "dev", url = function() return vim.env.ORA_DEV_URL or "" end },
        },
    },
}
```

### packer.nvim
```lua
use({
    "KaravellasYiannis/oravim.nvim",
    config = function()
        require("oravim").setup({
            -- optional configuration (see below)
        })
    end,
})
```

## Quick start
1. Start Neovim, then connect:

```vim
:OraConnect user/password@host:1521/service
```
Or run `:OraConnect` with no arguments to choose from `connections` (or type a connection string).

2. Toggle the drawer:

```vim
:OraToggle
```

3. Open a query buffer from the drawer, write SQL, and run it via your mapped key (or `:lua require("oravim").run()`).

## Live Demo

Real Neovim session showcasing completions, querying, and general workflow: [oravimdemo1.mp4](media/oravimdemo1.mp4)

## Usage

### Commands
- `:OraConnect [connection-string]`: connect to Oracle directly, or open the connection picker / prompt when omitted
- `:OraToggle`: open/close the drawer with schema objects and saved queries
- `:OraSave`: save the current query buffer into your saved queries list
- `:OraResultsSave`: save the current results buffer to a temp file and open it in a new tab

### Keymaps
Oravim does not register global keymaps by default. Map `require("oravim").run()` and `require("oravim").run({ selection = true })` to your preferred keys:

```lua
vim.keymap.set("n", "<F8>", function()
    require("oravim").run()
end, { desc = "Oravim: run" })

vim.keymap.set("x", "<F8>", function()
    require("oravim").run({ selection = true })
end, { desc = "Oravim: run selection" })
```

Query buffers also provide `<Plug>(OravimExecuteQuery)` in normal and visual modes.

### Results window controls (grid mode)
- `w` / `b`: next / previous column
- `]]` / `[[`: next / previous result table
- `<CR>`: show row vertically (`]r` / `[r` to step rows)
- `K`: show column metadata (type, nullability, default, constraints, indexes, comment) and full cell value in a floating window
- `gs`: sort by column (ascending → descending → original)
- `za`: expand or shrink current column width
- `zA`: show all rows / re-apply `results.grid.max_rows` cap
- `yc` / `yr` / `yA`: yank cell / row / entire table as TSV
- `q` / `g?`: close / help

### Drawer controls
- `<CR>` / `o`: open or toggle the focused item
- `q`: close the drawer
- `d`: delete selected buffer or saved query
- `R`: rename a saved query
- `<leader>C`: collapse all schema sections
- `<leader>E`: expand all schema sections

## Completion
Oravim sets `omnifunc` for the configured `query.filetype`.

### Native omnifunc
```lua
vim.bo.omnifunc = "v:lua.require'oravim.completion'.omnifunc"
```

### blink.cmp source
```lua
require("blink.cmp").setup({
    sources = {
        per_filetype = {
            sql = { "oravim", "buffer" },
            plsql = { "oravim", "buffer" },
        },
        providers = {
            oravim = {
                name = "oravim",
                module = "oravim.blink",
            },
        },
    },
})
```

## Configuration

```lua
require("oravim").setup({
    cli = "sqlplus",
    connections = {
        -- { name = "dev", url = "user/pass@host:1521/service" },
        -- { name = "prod", url = function() return vim.env.ORA_PROD_URL end },
    },
    drawer = {
        width = 40,
        position = "left", -- "left" or "right"
    },
    use_nerd_fonts = true,
    max_completion_items = 500,
    query = {
        filetype = "plsql",
        check_semicolon = true, -- show diagnostics for statements missing ';'
        default = "SELECT * FROM {table};",
        new_query = "",
        execute_on_save = false,
        tmp_dir = "/tmp/oravim",
        tmp_saved_dir = "/tmp/oravim/saved",
        saved_dir = vim.fn.stdpath("data") .. "/oravim/saved_queries",
    },
    results = {
        focus_on_execute = false,
        grid = {
            enabled = true, -- false: raw sqlplus output
            null = "∅",
            max_col_width = 40,
            max_rows = 1000,
            auto_height = 0.45, -- max share of screen height, or false
        },
    },
})
```

Highlight groups: `OravimGridHeader`, `OravimGridBorder`, `OravimGridNull`, `OravimGridNumber`, `OravimGridFooter`, `OravimGridOk`, `OravimGridError`.

## Data locations
- Temporary query buffers: `query.tmp_dir` (default: `/tmp/oravim`)
- Saved queries: `query.saved_dir` (default: `stdpath('data')/oravim/saved_queries`)

## Behavior notes
- The plugin extracts the schema owner from the connection string (the username before `/`).
- Only the current schema owner is shown in the drawer.
- `SP2-0158: unknown SET option` means your `sqlplus` is older than 12.2. Upgrade it or set `results.grid.enabled = false`.

## Troubleshooting
- `sqlplus not found on PATH`: install Oracle Instant Client or set `cli` to the full path.
- Run `:checkhealth oravim` for diagnostics.
- No completion items: connect first with `:OraConnect`, then open a buffer with the configured filetype.
