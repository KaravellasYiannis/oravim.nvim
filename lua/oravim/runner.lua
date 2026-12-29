---SQL execution helpers (sqlplus only).
---@class oravim.runner
local M = {}

---Build the SQL*Plus prelude for consistent formatting.
---@param csv? boolean Emit CSV for the results grid (requires sqlplus 12.2+).
---@return string
local function build_prelude(csv)
    local lines = {
        "SET FEEDBACK ON",
        "SET PAGESIZE 50000",
        "SET LONG 50000",
        "SET LINESIZE 32767",
        "SET TAB OFF",
        "SET SQLBLANKLINES ON",
        "SET TRIMSPOOL ON",
    }
    if csv then
        table.insert(lines, "SET LONGCHUNKSIZE 50000")
        table.insert(lines, "SET NUMWIDTH 38")
        table.insert(lines, "SET MARKUP CSV ON DELIMITER , QUOTE ON")
    end
    return table.concat(lines, "\n") .. "\n"
end

---Build a SQL*Plus payload for stdin.
---@param sql string
---@param opts? { csv?: boolean }
---@return string
local function to_payload(sql, opts)
    local payload = build_prelude(opts and opts.csv)
    local trimmed = vim.trim(sql)
    if trimmed ~= "" then
        payload = payload .. sql
        if not sql:match("\n$") then
            payload = payload .. "\n"
        end
    end
    return payload .. "EXIT;\n"
end

---Run SQL using sqlplus via vim.system and return async results.
---@param conn { cli: string, conn_string: string }
---@param sql string
---@param cb fun(ok: boolean, stdout: string, stderr: string)
---@param opts? { csv?: boolean }
function M.run(conn, sql, cb, opts)
    if not conn then
        cb(false, "", "no connection provided")
        return
    end
    local cmd = { conn.cli, "-S", "-L", conn.conn_string }
    local payload = to_payload(sql, opts)

    vim.system(cmd, { stdin = payload, text = true }, function(obj)
        vim.schedule(function()
            cb(obj.code == 0, obj.stdout or "", obj.stderr or "")
        end)
    end)
end

---Ping the connection with a simple query.
---@param conn { cli: string, conn_string: string }
---@param cb fun(ok: boolean, stdout: string, stderr: string)
function M.ping(conn, cb)
    M.run(conn, "SELECT 1 FROM dual;", cb, { csv = false })
end

return M
