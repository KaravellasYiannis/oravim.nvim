local oravim = require("oravim")
local cmd = vim.api.nvim_create_user_command

cmd("OraConnect", function(o)
  if o.args == "" then
    oravim.select_connection()
  else
    oravim.connect(o.args)
  end
end, { nargs = "?", desc = "Connect to Oracle, or pick a configured connection" })
cmd("OraToggle", function()
  oravim.toggle_ui()
end, { desc = "Toggle Oravim drawer" })
cmd("OraSave", function()
  require("oravim.query").save_query()
end, { nargs = 0, desc = "Save the current buffer" })
cmd("OraResultsSave", function()
  oravim.save_results()
end, { nargs = 0, desc = "Save results to a temp file" })
