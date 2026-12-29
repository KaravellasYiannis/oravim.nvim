local M = {}
local api, fn = vim.api, vim.fn
local ns = api.nvim_create_namespace("oravim_drawer")
local ctx, buf, win, items = nil, nil, nil, {}

local function valid_win()
  return win and api.nvim_win_is_valid(win)
end
local function use_nerd()
  return ctx and ctx.config and ctx.config.use_nerd_fonts
end

-- { key, label, object_type, nerd_icon, nerd_hl, ascii_hl, list_fn, open_mode }
local section_defs = {
  { "tables", "Tables", "TABLE", "󰓫", "String", "Type", "list_tables", "t" },
  { "views", "Views", "VIEW", "", "String", "Type", "list_views", "t" },
  { "functions", "Functions", "FUNCTION", "󰊕", "Function", "Function", nil, "s" },
  { "triggers", "Triggers", "TRIGGER", "", "Statement", "Statement", nil, "s" },
  { "packages", "Packages (spec)", "PACKAGE", "", "Keyword", "Keyword", nil, "s" },
  { "package_bodies", "Packages (body)", "PACKAGE BODY", "", "Keyword", "Keyword", nil, "s" },
  { "types", "Types", "TYPE", "󰆧", "Type", "Type", nil, "s" },
  { "type_bodies", "Type Bodies", "TYPE BODY", "", "Type", "Type", nil, "s" },
  { "queues", "Queues", "QUEUE", "", "Special", "Special", "list_queues" },
  { "queue_tables", "Queue Tables", "QUEUE TABLE", "", "Special", "Special", "list_queue_tables", "t" },
  { "indexes", "Indexes", "INDEX", "", "Identifier", "Identifier", "list_indexes" },
  { "constraints", "Constraints", "CONSTRAINT", "", "Constant", "Constant", "list_constraints" },
  {
    "materialized_views",
    "Materialized Views",
    "MATERIALIZED VIEW",
    "",
    "String",
    "Type",
    "list_materialized_views",
    "t",
  },
  { "sequences", "Sequences", "SEQUENCE", "󰎠", "Number", "Number", "list_sequences" },
  { "db_links", "Database Links", "DATABASE LINK", "", "String", "String", "list_db_links" },
  { "tablespaces", "Tablespaces", "TABLESPACE", "", "Directory", "Directory", "list_tablespaces" },
  { "clusters", "Clusters", "CLUSTER", "󰜢", "Identifier", "Identifier", "list_clusters" },
  { "schedules", "Schedules", "SCHEDULE", "", "Statement", "Statement", "list_schedules" },
  { "jobs", "Jobs", "JOB", "", "Statement", "Statement", "list_jobs" },
}
local by_key = {}
for _, d in ipairs(section_defs) do
  by_key[d[1]] = d
end

local base_icons = {
  db = { "", "Identifier", "*", "Identifier" },
  new_query = { "", "String", "+", "String" },
  saved_queries = { "", "Function", "", "PreProc" },
  saved_query = { "", "Function", "", "PreProc" },
  buffers = { "", "Directory", "", "Directory" },
  buffer = { "", "Directory", "", "Directory" },
  schema = { "󰌿", "Error", "", "Type" },
  info = { "", "Comment", "-", "Comment" },
  error = { "", "DiagnosticError", "!", "Error" },
}

local function build_line(indent, icon, text, toggle, sec, text_hl, count)
  local nerd = use_nerd()
  local label = string.rep("  ", indent)
  local hls, col = {}, #label
  if toggle ~= nil then
    local t = nerd and (toggle and "" or "") or (toggle and "-" or "+")
    label, hls[#hls + 1], col = label .. t .. " ", { "Text", col, col + #t }, col + #t + 1
  end
  if icon then
    local ic, grp
    if icon == "section" or icon == "object" then
      local d = by_key[sec]
      ic, grp = d and (nerd and d[4] or "") or "?", d and (nerd and d[5] or d[6]) or "Comment"
    else
      local b = base_icons[icon]
      ic, grp = b and (nerd and b[1] or b[3]) or "?", b and (nerd and b[2] or b[4]) or "Comment"
    end
    label, hls[#hls + 1], col = label .. ic .. " ", { grp, col, col + #ic }, col + #ic + 1
  end
  local text_start = col
  label = label .. (text or "")
  if text_hl then hls[#hls + 1] = { text_hl, text_start, #label } end
  if count ~= nil then
    local s = string.format(" (%d)", count)
    label, hls[#hls + 1] = label .. s, { "Number", #label + 1, #label + #s }
  end
  return label, hls, text_start
end

local function load_section(db, schema_name, key)
  local s_item = db.schemas.items[schema_name]
  local sec, def = s_item and s_item.sections[key], by_key[key]
  if not sec or not def or sec.loading or sec.loaded then return end
  ctx.ensure_conn(function(_, conn)
    sec.loading, sec.error = true, nil
    local cb = function(list, err)
      vim.schedule(function()
        sec.loading = false
        if list then
          sec.list, sec.loaded = list, true
        else
          sec.error = err or "load failed"
          ctx.notify("Section load failed: " .. sec.error, vim.log.levels.ERROR)
        end
        M.render()
      end)
    end
    if def[7] then
      ctx.schema[def[7]](conn, schema_name, cb)
    else
      ctx.schema.list_objects(conn, schema_name, def[3], cb)
    end
  end)
end

local function get_schema_item(db, name)
  if not db.schemas.items[name] then
    local sections = {}
    for _, d in ipairs(section_defs) do
      sections[d[1]] = { expanded = false, list = {}, loaded = false, loading = false }
    end
    db.schemas.items[name] = { expanded = false, sections = sections }
  end
  return db.schemas.items[name]
end

local function load_schemas(db)
  if db.schemas.loading or db.schemas.loaded then return end
  ctx.ensure_conn(function()
    db.schemas.loading = true
    vim.schedule(function()
      db.schemas.loading, db.schemas.loaded = false, true
      local name = db.schema_owner or ""
      if name == "" then
        ctx.notify("Schema load failed: unable to resolve schema owner", vim.log.levels.ERROR)
        db.schemas.list = {}
        return M.render()
      end
      db.schemas.list = { name }
      get_schema_item(db, name)
      for _, d in ipairs(section_defs) do
        load_section(db, name, d[1])
      end
      M.render()
    end)
  end)
end

local function render_db(lines, db)
  local function push(indent, icon, text, item, toggle, sec, text_hl, count)
    local label, hls, ts = build_line(indent, icon, text, toggle, sec, text_hl, count)
    item.highlights = hls
    lines[#lines + 1], items[#items + 1] = label, item
    return label, hls, ts
  end

  local status = db.conn_error ~= "" and " !" or ""
  local label, hls = build_line(0, "db", db.name .. status, nil, nil, "Identifier")
  local w = valid_win() and api.nvim_win_get_width(win) or (ctx.config.drawer and ctx.config.drawer.width)
  local pad = w and math.max(math.floor((w - fn.strdisplaywidth(label)) / 2), 0) or 0
  if pad > 0 then
    label = string.rep(" ", pad) .. label
    for _, hl in ipairs(hls) do
      hl[2], hl[3] = hl[2] + pad, hl[3] + pad
    end
  end
  if status ~= "" then hls[#hls + 1] = { "DiagnosticError", #label - 1, #label } end
  lines[#lines + 1], items[#items + 1] = label, { kind = "db", db = db, highlights = hls }

  push(0, "new_query", "New query", { kind = "new_query", db = db })
  push(
    0,
    "saved_queries",
    "Saved queries",
    { kind = "saved_queries", db = db },
    ctx.state.saved.expanded,
    nil,
    nil,
    #ctx.state.saved.list
  )
  for _, p in ipairs(ctx.state.saved.expanded and ctx.state.saved.list or {}) do
    push(2, "saved_query", fn.fnamemodify(p, ":t"), { kind = "saved_query", path = p })
  end

  push(0, "buffers", "Buffers", { kind = "buffers", db = db }, db.buffers.expanded, nil, nil, #db.buffers.list)
  for _, p in ipairs(db.buffers.expanded and db.buffers.list or {}) do
    local tmp = vim.tbl_contains(db.buffers.tmp, p) or (db.tmp_dir ~= "" and p:find(db.tmp_dir, 1, true) == 1)
    local name = fn.fnamemodify(p, ":t") .. (tmp and "*" or "")
    local bl, bhls, ts = push(2, "buffer", name, { kind = "buffer", db = db, path = p })
    if ctx.state.active_buffer_path == p then table.insert(bhls, 1, { "Special", 0, #bl }) end
    if tmp then bhls[#bhls + 1] = { "Comment", ts + #name - 1, ts + #name } end
  end

  if not db.schemas.loaded and not db.schemas.loading then load_schemas(db) end
  if db.schemas.loading then push(0, "info", "(loading...)", { kind = "info" }) end
  if db.schemas.loaded and #db.schemas.list == 0 then push(0, "info", "(no schemas)", { kind = "info" }) end

  for _, sname in ipairs(db.schemas.list) do
    local s_item = get_schema_item(db, sname)
    push(0, "schema", sname, { kind = "schema", db = db, schema = sname }, s_item.expanded)
    for _, d in ipairs(s_item.expanded and section_defs or {}) do
      local sec = s_item.sections[d[1]]
      push(
        1,
        "section",
        d[2],
        { kind = "section", db = db, schema = sname, section = d[1] },
        sec.expanded,
        d[1],
        nil,
        sec.loaded and #sec.list or 0
      )
      if sec.expanded and sec.loading then
        push(3, "info", "(loading...)", { kind = "info" })
      elseif sec.expanded and sec.error then
        push(3, "error", "(error: " .. sec.error .. ")", { kind = "info" })
      elseif sec.expanded then
        for _, obj in ipairs(sec.list) do
          push(
            3,
            "object",
            obj,
            { kind = "object", db = db, schema = sname, name = obj, object_type = d[3], section = d[1] },
            nil,
            d[1]
          )
        end
      end
    end
  end
end

function M.render()
  if not (buf and api.nvim_buf_is_valid(buf)) then return end
  items = {}
  local lines = {}
  if ctx.state.current then render_db(lines, ctx.state.current) end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for idx, item in ipairs(items) do
    for _, hl in ipairs(item.highlights or {}) do
      api.nvim_buf_set_extmark(buf, ns, idx - 1, hl[2], { end_col = hl[3], hl_group = hl[1] })
    end
  end
end

local function set_all_expanded(expanded)
  local db = ctx.state.current
  if not db then return end
  if not db.schemas.loaded and not db.schemas.loading then return load_schemas(db) end
  for _, sname in ipairs(db.schemas.list) do
    local s_item = db.schemas.items[sname]
    if s_item then
      s_item.expanded = expanded
      for _, d in ipairs(section_defs) do
        local sec = s_item.sections[d[1]]
        sec.expanded = expanded
        if not sec.loaded and not sec.loading then load_section(db, sname, d[1]) end
      end
    end
  end
  M.render()
end

function M.collapse_all()
  set_all_expanded(false)
end
function M.expand_all()
  set_all_expanded(true)
end

local function current_item()
  return items[api.nvim_win_get_cursor(win)[1]]
end

local function handle_enter()
  local item = current_item()
  if not item or item.kind == "db" then return end
  local k = item.kind
  if k == "new_query" then
    ctx.query.open_new()
  elseif k == "buffer" or k == "saved_query" then
    ctx.query.open_buffer(item.path)
  elseif k == "object" then
    local mode = by_key[item.section] and by_key[item.section][8]
    if mode == "t" then
      ctx.query.open_table(item.schema, item.name)
    elseif mode == "s" then
      ctx.query.open_source(item.schema, item.name, item.object_type)
    else
      ctx.notify("No preview available for " .. (item.object_type or "object") .. " objects.")
    end
  else
    local node = (k == "saved_queries" and ctx.state.saved)
      or ((k == "buffers" or k == "schemas") and item.db[k])
      or (k == "schema" and item.db.schemas.items[item.schema])
      or (
        k == "section"
        and item.db.schemas.items[item.schema]
        and item.db.schemas.items[item.schema].sections[item.section]
      )
    if not node then return end
    node.expanded = not node.expanded
    if k == "section" and node.expanded then load_section(item.db, item.schema, item.section) end
    M.render()
  end
end

local function open_buffer()
  if valid_win() then return api.nvim_set_current_win(win) end
  local pos = ctx.config.drawer.position == "right" and "botright" or "topleft"
  vim.cmd("vertical " .. pos .. " new | vertical resize " .. ctx.config.drawer.width)
  win, buf = api.nvim_get_current_win(), api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(win, buf)
  vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = "nofile", "wipe", false
  vim.bo[buf].filetype, vim.bo[buf].modifiable, vim.bo[buf].buflisted = "oravimui", false, false
  vim.wo[win].number, vim.wo[win].relativenumber, vim.wo[win].wrap = false, false, false
  vim.wo[win].signcolumn, vim.wo[win].cursorline = "no", true

  local function map(lhs, rhs, silent)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = silent })
  end
  map("<CR>", handle_enter, true)
  map("o", handle_enter, true)
  map("q", M.toggle, true)
  map("<leader>C", M.collapse_all, true)
  map("<leader>E", M.expand_all, true)
  map("<2-LeftMouse>", function()
    local m = valid_win() and fn.getmousepos()
    if m and m.winid == win and m.line > 0 then
      api.nvim_win_set_cursor(win, { m.line, 0 })
      handle_enter()
    end
  end, true)
  map("R", function()
    local item = current_item()
    if not item then return end
    if item.kind == "saved_query" then
      ctx.storage.rename_saved_query(item.path, fn.input("Moving " .. item.path .. " to : ", item.path, "file"))
      ctx.state.saved.list = ctx.storage.load_saved_queries(ctx.config.query.saved_dir)
    end
    M.render()
  end)
  map("d", function()
    local item = current_item()
    if not item then return end
    if item.kind == "buffer" then
      if fn.confirm("Close query buffer?", "&Yes\n&No") == 1 then ctx.query.delete_buffer(item.db, item.path) end
    elseif item.kind == "saved_query" then
      if fn.confirm(("Confirm deletion of the file <%s>"):format(item.path), "&Yes\n&No", 2) == 2 then return end
      ctx.query.delete_buffer(ctx.state.current, item.path)
      ctx.storage.delete_saved_query(item.path)
      ctx.notify(item.path .. " has be deleted", vim.log.levels.INFO)
      ctx.state.saved.list = ctx.storage.load_saved_queries(ctx.config.query.saved_dir)
      M.render()
    end
  end, true)
end

function M.setup(options)
  ctx = options
end
function M.open()
  open_buffer()
  M.render()
end
function M.toggle()
  if valid_win() then
    api.nvim_win_close(win, true)
    win, buf = nil, nil
  else
    M.open()
  end
end

return M
