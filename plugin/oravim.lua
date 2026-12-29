---Neovim plugin entry for user commands.
---@module oravim.plugin
local oravim = require("oravim")
local query = require("oravim.query")

vim.api.nvim_create_user_command("OraConnect", function(opts)
    if opts.args == "" then
        oravim.select_connection()
    else
        oravim.connect(opts.args)
    end
end, { nargs = "?", desc = "Connect to Oracle, or pick a configured connection" })

vim.api.nvim_create_user_command("OraToggle", function()
    oravim.toggle_ui()
end, { desc = "Toggle Oravim drawer" })

vim.api.nvim_create_user_command("OraSave", function()
    query.save_query()
end, { nargs = 0, desc = "Save the current buffer" })

vim.api.nvim_create_user_command("OraResultsSave", function()
    oravim.save_results()
end, { nargs = 0, desc = "Save results to a temp file" })
