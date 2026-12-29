---Schema metadata queries.
---@class oravim.schema
local runner = require("oravim.runner")

local M = {}

---Parse newline-delimited output into a list.
---@param out string
---@return string[]
local function parse_lines(out)
    local items = {}
    for line in string.gmatch(out or "", "[^\r\n]+") do
        local trimmed = vim.trim(line)
        if trimmed ~= "" then
            table.insert(items, trimmed)
        end
    end
    return items
end

---Parse source output lines, trimming the first blank line.
---@param out string
---@return string[]
local function parse_source_lines(out)
    if not out or out == "" then
        return {}
    end
    local items = {}
    local lines = vim.split(out, "\n", { plain = true, trimempty = false })
    local skipping = true -- omit the first blank line
    for _, line in ipairs(lines) do
        line = line:gsub("\r$", "")
        if skipping and line == "" then
            skipping = false
        else
            table.insert(items, line)
        end
    end
    return items
end

---Escape and wrap a value in single quotes for SQL.
---@param value? string
---@return string
local function quote(value)
    return "'" .. (value or ""):gsub("'", "''") .. "'"
end

---Wrap a SQL fragment with SQL*Plus metadata formatting options.
---@param sql string
---@return string
local function wrap_query(sql)
    return table.concat({
        "SET HEADING OFF",
        "SET FEEDBACK OFF",
        "SET PAGESIZE 50000",
        "SET LONG 50000",
        "SET LINESIZE 32767",
        sql,
    }, "\n")
end

---Run a metadata query and parse the output lines.
---@param conn table
---@param sql string|nil
---@param missing_err string
---@param cb fun(list?: string[]|nil, err?: string)
---@param parser? fun(out: string): string[]
local function run_query(conn, sql, missing_err, cb, parser)
    if not sql then
        cb(nil, missing_err)
        return
    end
    runner.run(conn, sql, function(ok, out, err)
        if not ok then
            cb(nil, err ~= "" and err or out)
            return
        end
        cb((parser or parse_lines)(out))
    end, { csv = false })
end

---Build a simple owner-filtered metadata query.
---@param schema_name string|nil
---@param sql_fmt string
---@return string|nil
local function by_schema(schema_name, sql_fmt)
    if not schema_name or schema_name == "" then
        return nil
    end
    return wrap_query(string.format(sql_fmt, quote(schema_name)))
end

function M.list_schemas(conn, cb)
    local sql = wrap_query("SELECT username FROM all_users U WHERE 1 = 1 AND U.common = 'NO' ORDER BY username;")
    run_query(conn, sql, "missing query", cb)
end

function M.list_tables(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT table_name FROM all_tables WHERE owner = %s ORDER BY table_name;"), "missing schema", cb)
end

function M.list_views(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT view_name FROM all_views WHERE owner = %s ORDER BY view_name;"), "missing schema", cb)
end

function M.list_packages(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT object_name FROM all_objects WHERE owner = %s AND object_type = 'PACKAGE' ORDER BY object_name;"), "missing schema", cb)
end

function M.list_objects(conn, schema_name, object_type, cb)
    local sql
    if schema_name and schema_name ~= "" and object_type and object_type ~= "" then
        sql = wrap_query(string.format(
            "SELECT object_name FROM all_objects WHERE owner = %s AND object_type = %s ORDER BY object_name;",
            quote(schema_name),
            quote(object_type)
        ))
    end
    run_query(conn, sql, "missing schema or object type", cb)
end

function M.get_source(conn, schema_name, object_name, object_type, cb)
    local sql
    if schema_name and schema_name ~= "" and object_name and object_name ~= "" and object_type and object_type ~= "" then
        sql = wrap_query(string.format(
            "SELECT text FROM all_source WHERE owner = %s AND name = %s AND type = %s ORDER BY line;",
            quote(schema_name),
            quote(object_name),
            quote(object_type)
        ))
    end
    run_query(conn, sql, "missing schema, object name, or type", cb, parse_source_lines)
end

function M.list_columns(conn, schema_name, table_name, cb)
    local sql
    if schema_name and schema_name ~= "" and table_name and table_name ~= "" then
        sql = wrap_query(string.format(
            "SELECT column_name FROM all_tab_columns WHERE owner = %s AND table_name = %s ORDER BY column_id;",
            quote(schema_name),
            quote(table_name)
        ))
    end
    run_query(conn, sql, "missing schema or table", cb)
end

function M.list_package_members(conn, schema_name, package_name, cb)
    local sql
    if schema_name and schema_name ~= "" and package_name and package_name ~= "" then
        sql = wrap_query(string.format(
            "SELECT DISTINCT procedure_name FROM all_procedures WHERE owner = %s AND object_name = %s AND procedure_name IS NOT NULL ORDER BY procedure_name;",
            quote(schema_name),
            quote(package_name)
        ))
    end
    run_query(conn, sql, "missing schema or package", cb)
end

function M.list_queues(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT name FROM all_queues WHERE owner = %s ORDER BY name;"), "missing schema", cb)
end

function M.list_queue_tables(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT queue_table FROM all_queue_tables WHERE owner = %s ORDER BY queue_table;"), "missing schema", cb)
end

function M.list_indexes(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT index_name FROM all_indexes WHERE owner = %s ORDER BY index_name;"), "missing schema", cb)
end

function M.list_constraints(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT constraint_name FROM all_constraints WHERE owner = %s ORDER BY constraint_name;"), "missing schema", cb)
end

function M.list_materialized_views(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT mview_name FROM all_mviews WHERE owner = %s ORDER BY mview_name;"), "missing schema", cb)
end

function M.list_sequences(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT sequence_name FROM all_sequences WHERE sequence_owner = %s ORDER BY sequence_name;"), "missing schema", cb)
end

function M.list_db_links(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT db_link FROM all_db_links WHERE owner = %s ORDER BY db_link;"), "missing schema", cb)
end

function M.list_tablespaces(conn, _, cb)
    run_query(conn, wrap_query("SELECT tablespace_name FROM user_tablespaces ORDER BY tablespace_name;"), "missing query", cb)
end

function M.list_clusters(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT cluster_name FROM all_clusters WHERE owner = %s ORDER BY cluster_name;"), "missing schema", cb)
end

function M.list_schedules(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT schedule_name FROM all_scheduler_schedules WHERE owner = %s ORDER BY schedule_name;"), "missing schema", cb)
end

function M.list_jobs(conn, schema_name, cb)
    run_query(conn, by_schema(schema_name, "SELECT job_name FROM all_scheduler_jobs WHERE owner = %s ORDER BY job_name;"), "missing schema", cb)
end

---Format an Oracle column data type string.
---@param data_type string
---@param length string
---@param precision string
---@param scale string
---@return string
local function format_type(data_type, length, precision, scale)
    local upper = (data_type or ""):upper()
    if upper == "NUMBER" then
        if precision ~= "" and scale ~= "" and scale ~= "0" then
            return string.format("NUMBER(%s,%s)", precision, scale)
        elseif precision ~= "" then
            return string.format("NUMBER(%s)", precision)
        end
        return "NUMBER"
    end
    if (upper == "VARCHAR2" or upper == "CHAR" or upper == "NVARCHAR2" or upper == "NCHAR" or upper == "RAW")
        and length ~= "" then
        return string.format("%s(%s)", upper, length)
    end
    return data_type
end

---Fetch column types, nullability, and comments for a list of tables in one query.
---@param conn table
---@param owner string
---@param table_names string[]
---@param cb fun(by_table?: table<string, table<string, table>>|nil, err?: string)
function M.list_column_details(conn, owner, table_names, cb)
    if not owner or owner == "" or not table_names or #table_names == 0 then
        cb({})
        return
    end
    local quoted = {}
    for _, name in ipairs(table_names) do
        quoted[#quoted + 1] = quote(name:upper())
    end
    local sql = string.format(
        [[SELECT c.table_name,
       c.column_name,
       c.data_type,
       c.data_length,
       c.data_precision,
       c.data_scale,
       c.nullable,
       m.comments
  FROM all_tab_columns c
  LEFT JOIN all_col_comments m
    ON m.owner = c.owner
   AND m.table_name = c.table_name
   AND m.column_name = c.column_name
 WHERE c.owner = %s
   AND c.table_name IN (%s)
 ORDER BY c.table_name, c.column_id;]],
        quote(owner:upper()),
        table.concat(quoted, ", ")
    )
    runner.run(conn, sql, function(ok, out, err)
        if not ok then
            cb(nil, err ~= "" and err or out)
            return
        end
        local grid = require("oravim.grid")
        local blocks = grid.parse(out)
        local by_table = {}
        for _, name in ipairs(table_names) do
            by_table[name:upper()] = {}
        end
        for _, block in ipairs(blocks) do
            if block.kind == "table" then
                for _, row in ipairs(block.rows) do
                    local tbl = (row[1] and row[1].text or ""):upper()
                    local col = (row[2] and row[2].text or ""):upper()
                    if tbl ~= "" and col ~= "" then
                        by_table[tbl] = by_table[tbl] or {}
                        by_table[tbl][col] = {
                            table = tbl,
                            column = col,
                            type = format_type(
                                row[3] and row[3].text or "",
                                row[4] and row[4].text or "",
                                row[5] and row[5].text or "",
                                row[6] and row[6].text or ""
                            ),
                            nullable = (row[7] and row[7].text or "Y") ~= "N",
                            comment = row[8] and row[8].text or "",
                        }
                    end
                end
            end
        end
        cb(by_table)
    end, { csv = true })
end

return M
