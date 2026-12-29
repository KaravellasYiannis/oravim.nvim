local M = {}

local BASE_PRELUDE = table.concat({
  "SET FEEDBACK ON",
  "SET PAGESIZE 50000",
  "SET LONG 50000",
  "SET LINESIZE 32767",
  "SET TAB OFF",
  "SET SQLBLANKLINES ON",
  "SET TRIMSPOOL ON",
}, "\n") .. "\n"

local CSV_PRELUDE = BASE_PRELUDE .. "SET LONGCHUNKSIZE 50000\nSET NUMWIDTH 38\nSET MARKUP CSV ON DELIMITER , QUOTE ON\n"

function M.run(conn, sql, cb, opts)
  if not conn then
    cb(false, "", "no connection provided")
    return
  end
  local payload = (opts and opts.csv) and CSV_PRELUDE or BASE_PRELUDE
  if vim.trim(sql) ~= "" then payload = payload .. sql .. (sql:match("\n$") and "" or "\n") end
  vim.system({ conn.cli, "-S", "-L", conn.conn_string }, { stdin = payload .. "EXIT;\n", text = true }, function(obj)
    vim.schedule(function()
      cb(obj.code == 0, obj.stdout or "", obj.stderr or "")
    end)
  end)
end

function M.ping(conn, cb)
  M.run(conn, "SELECT 1 FROM dual;", cb, { csv = false })
end

return M
