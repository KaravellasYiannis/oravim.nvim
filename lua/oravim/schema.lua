local runner = require("oravim.runner")
local M = {}

local META = "SET HEADING OFF\nSET FEEDBACK OFF\nSET PAGESIZE 50000\nSET LONG 50000\nSET LINESIZE 32767\n"

local function quote(v)
  return "'" .. (v or ""):gsub("'", "''") .. "'"
end

local function parse_lines(out)
  local items = {}
  for line in (out or ""):gmatch("[^\r\n]+") do
    local t = vim.trim(line)
    if t ~= "" then items[#items + 1] = t end
  end
  return items
end

local function parse_source(out)
  if not out or out == "" then return {} end
  local items, skip = {}, true
  for _, line in ipairs(vim.split(out, "\n", { plain = true, trimempty = false })) do
    line = line:gsub("\r$", "")
    if skip and line == "" then
      skip = false
    else
      items[#items + 1] = line
    end
  end
  return items
end

local function run_query(conn, sql, missing_err, cb, parser)
  if not sql then return cb(nil, missing_err) end
  runner.run(conn, META .. sql, function(ok, out, err)
    if not ok then return cb(nil, err ~= "" and err or out) end
    cb((parser or parse_lines)(out))
  end, { csv = false })
end

for fn_name, fmt in pairs({
  list_tables = "SELECT table_name FROM all_tables WHERE owner = %s ORDER BY table_name;",
  list_views = "SELECT view_name FROM all_views WHERE owner = %s ORDER BY view_name;",
  list_packages = "SELECT object_name FROM all_objects WHERE owner = %s AND object_type = 'PACKAGE' ORDER BY object_name;",
  list_queues = "SELECT name FROM all_queues WHERE owner = %s ORDER BY name;",
  list_queue_tables = "SELECT queue_table FROM all_queue_tables WHERE owner = %s ORDER BY queue_table;",
  list_indexes = "SELECT index_name FROM all_indexes WHERE owner = %s ORDER BY index_name;",
  list_constraints = "SELECT constraint_name FROM all_constraints WHERE owner = %s ORDER BY constraint_name;",
  list_materialized_views = "SELECT mview_name FROM all_mviews WHERE owner = %s ORDER BY mview_name;",
  list_sequences = "SELECT sequence_name FROM all_sequences WHERE sequence_owner = %s ORDER BY sequence_name;",
  list_db_links = "SELECT db_link FROM all_db_links WHERE owner = %s ORDER BY db_link;",
  list_clusters = "SELECT cluster_name FROM all_clusters WHERE owner = %s ORDER BY cluster_name;",
  list_schedules = "SELECT schedule_name FROM all_scheduler_schedules WHERE owner = %s ORDER BY schedule_name;",
  list_jobs = "SELECT job_name FROM all_scheduler_jobs WHERE owner = %s ORDER BY job_name;",
}) do
  M[fn_name] = function(conn, s, cb)
    run_query(conn, (s and s ~= "") and string.format(fmt, quote(s)) or nil, "missing schema", cb)
  end
end

function M.list_schemas(conn, cb)
  run_query(
    conn,
    "SELECT username FROM all_users U WHERE 1 = 1 AND U.common = 'NO' ORDER BY username;",
    "missing query",
    cb
  )
end

function M.list_tablespaces(conn, _, cb)
  run_query(conn, "SELECT tablespace_name FROM user_tablespaces ORDER BY tablespace_name;", "missing query", cb)
end

for fn_name, spec in pairs({
  list_objects = {
    "SELECT object_name FROM all_objects WHERE owner = %s AND object_type = %s ORDER BY object_name;",
    "missing schema or object type",
  },
  list_columns = {
    "SELECT column_name FROM all_tab_columns WHERE owner = %s AND table_name = %s ORDER BY column_id;",
    "missing schema or table",
  },
  list_package_members = {
    "SELECT DISTINCT procedure_name FROM all_procedures WHERE owner = %s AND object_name = %s AND procedure_name IS NOT NULL ORDER BY procedure_name;",
    "missing schema or package",
  },
}) do
  M[fn_name] = function(conn, a, b, cb)
    run_query(
      conn,
      (a and a ~= "" and b and b ~= "") and string.format(spec[1], quote(a), quote(b)) or nil,
      spec[2],
      cb
    )
  end
end

function M.get_source(conn, owner, name, kind, cb)
  local sql = (owner and owner ~= "" and name and name ~= "" and kind and kind ~= "")
      and string.format(
        "SELECT text FROM all_source WHERE owner = %s AND name = %s AND type = %s ORDER BY line;",
        quote(owner),
        quote(name),
        quote(kind)
      )
    or nil
  run_query(conn, sql, "missing schema, object name, or type", cb, parse_source)
end

local sized = { VARCHAR2 = true, CHAR = true, NVARCHAR2 = true, NCHAR = true, RAW = true }

local function format_type(dtype, len, prec, scale)
  local u = (dtype or ""):upper()
  if u == "NUMBER" then
    if prec ~= "" and scale ~= "" and scale ~= "0" then return string.format("NUMBER(%s,%s)", prec, scale) end
    return prec ~= "" and string.format("NUMBER(%s)", prec) or "NUMBER"
  end
  return (sized[u] and len ~= "") and string.format("%s(%s)", u, len) or dtype
end

function M.list_column_details(conn, owner, table_names, cb)
  if not owner or owner == "" or not table_names or #table_names == 0 then return cb({}) end
  local quoted = vim.tbl_map(function(n)
    return quote(n:upper())
  end, table_names)
  local sql = string.format(
    "SELECT c.table_name, c.column_name, c.data_type, c.data_length, c.data_precision, c.data_scale, c.nullable, m.comments,"
      .. " (SELECT LISTAGG("
      .. " CASE con.constraint_type"
      .. " WHEN 'P' THEN 'PK (' || con.constraint_name || ')'"
      .. " WHEN 'U' THEN 'UNIQUE (' || con.constraint_name || ')'"
      .. " WHEN 'R' THEN 'FK -> ' || NVL2(rcc.table_name, rcc.table_name || '.' || rcc.column_name, con.r_constraint_name) || ' (' || con.constraint_name || ')'"
      .. " WHEN 'C' THEN 'CHECK (' || con.constraint_name || ')' END,"
      .. " '; ' ON OVERFLOW TRUNCATE '...') WITHIN GROUP (ORDER BY DECODE(con.constraint_type, 'P', 1, 'R', 2, 'U', 3, 4), con.constraint_name)"
      .. " FROM all_cons_columns cc JOIN all_constraints con ON con.owner = cc.owner AND con.constraint_name = cc.constraint_name"
      .. " LEFT JOIN all_cons_columns rcc ON con.constraint_type = 'R' AND rcc.owner = con.r_owner AND rcc.constraint_name = con.r_constraint_name AND rcc.position = cc.position"
      .. " WHERE cc.owner = c.owner AND cc.table_name = c.table_name AND cc.column_name = c.column_name"
      .. " AND (con.constraint_type IN ('P', 'R', 'U') OR (con.constraint_type = 'C' AND con.generated = 'USER NAME'))),"
      .. " (SELECT LISTAGG(ic.index_name || CASE WHEN ix.uniqueness = 'UNIQUE' THEN ' (UNIQUE)' ELSE '' END,"
      .. " ', ' ON OVERFLOW TRUNCATE '...') WITHIN GROUP (ORDER BY ic.index_name)"
      .. " FROM all_ind_columns ic JOIN all_indexes ix ON ix.owner = ic.index_owner AND ix.index_name = ic.index_name"
      .. " WHERE ic.table_owner = c.owner AND ic.table_name = c.table_name AND ic.column_name = c.column_name),"
      .. " c.data_default"
      .. " FROM all_tab_columns c LEFT JOIN all_col_comments m"
      .. " ON m.owner = c.owner AND m.table_name = c.table_name AND m.column_name = c.column_name"
      .. " WHERE c.owner = %s AND c.table_name IN (%s) ORDER BY c.table_name, c.column_id;",
    quote(owner:upper()),
    table.concat(quoted, ", ")
  )
  runner.run(conn, sql, function(ok, out, err)
    if not ok then return cb(nil, err ~= "" and err or out) end
    local by_table = {}
    for _, n in ipairs(table_names) do
      by_table[n:upper()] = {}
    end
    for _, b in ipairs(require("oravim.grid").parse(out)) do
      for _, row in ipairs(b.kind == "table" and b.rows or {}) do
        local c = function(i)
          return row[i] and row[i].text or ""
        end
        local tbl, col = c(1):upper(), c(2):upper()
        if tbl ~= "" and col ~= "" then
          by_table[tbl] = by_table[tbl] or {}
          by_table[tbl][col] = {
            table = tbl,
            column = col,
            type = format_type(c(3), c(4), c(5), c(6)),
            nullable = (row[7] and row[7].text or "Y") ~= "N",
            comment = c(8),
            constraints = c(9),
            indexes = c(10),
            default = vim.trim(c(11)),
          }
        end
      end
    end
    cb(by_table)
  end, { csv = true })
end

return M
