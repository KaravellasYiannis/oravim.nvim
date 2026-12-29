local M = { cache = {}, buffer_state = {} }
local api = vim.api
local ctx, notified = nil, {}
local reserved = { ON = true, WHERE = true, JOIN = true, INNER = true, LEFT = true, RIGHT = true, FULL = true }

local function notify_once(key, msg, level)
  if notified[key] then return end
  notified[key] = true
  if ctx and ctx.notify then
    ctx.notify(msg, level)
  else
    vim.schedule(function()
      vim.notify(msg, level or vim.log.levels.INFO, { title = "oravim" })
    end)
  end
end

local function schedule_completion(buf)
  vim.schedule(function()
    local m = vim.fn.mode()
    if api.nvim_buf_is_valid(buf) and api.nvim_get_current_buf() == buf and (m == "i" or m == "ic") then
      api.nvim_feedkeys(api.nvim_replace_termcodes("<C-x><C-o>", true, false, true), "n", true)
    end
  end)
end

local function get_cache(conn, owner)
  local key = conn and (conn.conn_string or conn.url or conn.name) or ""
  if key == "" then return nil, nil end
  local c = M.cache[key]
  if not c or c.schema_owner ~= owner then
    c = {
      schema_owner = owner,
      relations_version = 0,
      columns_by_table = {},
      members_by_package = {},
      loading = { columns = {}, members = {} },
    }
    M.cache[key] = c
  end
  return c, key
end

local function load_list(cache, field, fn_name, conn, owner, on_done)
  if cache[field] or cache.loading[field] then return end
  cache.loading[field] = true
  ctx.schema[fn_name](conn, owner, function(list, err)
    cache.loading[field], cache[field] = false, list or {}
    if not list then notify_once(field .. "_" .. owner, err or ("Unable to load " .. field), vim.log.levels.ERROR) end
    if on_done then on_done() end
  end)
end

local function load_keyed(cache, kind, name, conn, owner, buf, on_update, sched)
  local spec = kind == "col" and { "columns_by_table", "columns", "list_columns", "columns" }
    or { "members_by_package", "members", "list_package_members", "package members" }
  local key = name and name ~= "" and name:upper() or nil
  if not key then return nil end
  if cache[spec[1]][key] then return cache[spec[1]][key] end
  if cache.loading[spec[2]][key] then return nil end
  cache.loading[spec[2]][key] = true
  ctx.schema[spec[3]](conn, owner, name, function(list, err)
    cache.loading[spec[2]][key], cache[spec[1]][key] = false, list or {}
    if not list then
      return notify_once(spec[2] .. "_" .. key, err or ("Unable to load " .. spec[4]), vim.log.levels.ERROR)
    end
    if on_update then on_update() end
    if sched ~= false then schedule_completion(buf) end
  end)
end

local function build_lookup(list)
  local map = {}
  for _, name in ipairs(list or {}) do
    map[name:upper()] = name
  end
  return map
end

local function get_aliases(buf, relations, rel_lookup, conn_key, version)
  local tick, st = api.nvim_buf_get_changedtick(buf), M.buffer_state[buf]
  if st and st.tick == tick and st.conn_key == conn_key and st.relations_version == version then
    return st.aliases, st.alias_order
  end
  local amap, aorder = {}, {}
  for _, line in ipairs(relations and #relations > 0 and api.nvim_buf_get_lines(buf, 0, -1, false) or {}) do
    local upper = line:upper()
    for _, kw in ipairs({ "FROM", "JOIN" }) do
      local pat, start = "%f[%w_]" .. kw .. "%s+([%w_#$]+)%s+()([%w_#$]+)()", 1
      while true do
        local s, e, tu, as, au, ae = upper:find(pat, start)
        if not s then break end
        if rel_lookup[tu] and not reserved[au] and not amap[au] then
          amap[au], aorder[#aorder + 1] = { alias = line:sub(as, ae - 1), table = rel_lookup[tu] }, au
        end
        start = e + 1
      end
    end
  end
  M.buffer_state[buf] =
    { aliases = amap, alias_order = aorder, tick = tick, conn_key = conn_key, relations_version = version }
  return amap, aorder
end

function M.setup(options)
  ctx = options
end

function M.collect(opts)
  if not ctx then error("oravim.completion not initialized") end
  opts = opts or {}
  local db = ctx.state and ctx.state.current
  if not db or not db.conn then
    local msg = not db and "No connection selected. Use :OraConnect or the drawer."
      or (db.conn_error ~= "" and db.conn_error or "Unable to connect")
    notify_once("no_connection", msg, vim.log.levels.ERROR)
    return {}, false
  end
  notified.no_connection = nil

  local owner = db.schema_owner or ""
  if owner == "" then
    notify_once("no_schema", "Schema owner not set", vim.log.levels.ERROR)
    return {}, false
  end
  local cache, conn_key = get_cache(db.conn, owner)
  if not cache then return {}, false end

  local buf, on_update, sched = opts.buf or api.nvim_get_current_buf(), opts.on_update, opts.schedule ~= false
  local function merge_rel()
    if cache.tables and cache.views then
      cache.relations = vim.list_extend(vim.list_extend({}, cache.tables), cache.views)
      cache.relations_version = (cache.relations_version or 0) + 1
    end
  end
  load_list(cache, "packages", "list_packages", db.conn, owner, function()
    if on_update then on_update() end
    if sched then schedule_completion(buf) end
  end)
  for _, spec in ipairs({ { "tables", "list_tables" }, { "views", "list_views" } }) do
    load_list(cache, spec[1], spec[2], db.conn, owner, function()
      merge_rel()
      if on_update then on_update() end
    end)
  end
  if not (cache.tables and cache.views) then return {}, true end
  if not cache.relations then merge_rel() end

  local rel_lookup, view_lookup, pkg_lookup =
    build_lookup(cache.relations), build_lookup(cache.views), build_lookup(cache.packages)
  local aliases, alias_order = get_aliases(buf, cache.relations, rel_lookup, conn_key, cache.relations_version)

  local base, match_base = opts.base or "", opts.match_base ~= false
  local base_u = match_base and base:upper() or ""
  local line, col =
    opts.line or api.nvim_get_current_line(), opts.col ~= nil and opts.col or api.nvim_win_get_cursor(0)[2]
  local left = line:sub(1, col):match("([%w_#$]+)%.([%w_#$]*)$")
  if not left and base == "" and not opts.include_empty then return {}, false end

  local max_items, items = ctx.config.max_completion_items or 200, {}
  local function add_groups(groups)
    for _, g in ipairs(groups) do
      local n = 0
      for _, word in ipairs(g[1] or {}) do
        if not match_base or base_u == "" or word:upper():sub(1, #base_u) == base_u then
          n = n + 1
          items[#items + 1] = {
            word = word,
            abbr = word,
            menu = "[Ora]",
            info = type(g[3]) == "function" and g[3](word) or g[3],
            kind = g[2],
          }
          if n >= max_items then break end
        end
      end
    end
  end

  if left then
    local lu = left:upper()
    if lu == owner then
      add_groups({ { cache.tables, "T", "table" }, { cache.views, "V", "view" }, { cache.packages, "P", "package" } })
      return items, false
    end
    local tbl, pkg = rel_lookup[lu] or (aliases[lu] and aliases[lu].table), pkg_lookup[lu]
    if not tbl and not pkg then return {}, false end
    local cols = tbl and load_keyed(cache, "col", tbl, db.conn, owner, buf, on_update, sched)
    local mems = pkg and load_keyed(cache, "mem", pkg, db.conn, owner, buf, on_update, sched)
    add_groups({ { cols, "C", tbl and ("column of " .. tbl) }, { mems, "M", pkg and ("member of " .. pkg) } })
    return items, (tbl ~= nil and not cols) or (pkg ~= nil and not mems)
  end

  add_groups({
    { { owner }, "S", "schema" },
    { cache.tables, "T", "table" },
    { cache.views, "V", "view" },
    { cache.packages, "P", "package" },
    {
      vim.tbl_map(function(k)
        return aliases[k].alias
      end, alias_order),
      "A",
      function(w)
        local e = aliases[w:upper()]
        return (e and view_lookup[e.table:upper()]) and "view" or "table"
      end,
    },
  })
  return items, false
end

function M.get_filetype()
  return (ctx and ctx.config and ctx.config.query and ctx.config.query.filetype) or "plsql"
end

function M.omnifunc(findstart, base)
  if findstart == 1 then
    local line, col = api.nvim_get_current_line(), api.nvim_win_get_cursor(0)[2]
    while col > 0 and line:sub(col, col):match("[%w_#$]") do
      col = col - 1
    end
    return col
  end
  return (M.collect({ base = base, match_base = true, include_empty = false, schedule = true }))
end

return M
