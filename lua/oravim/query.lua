local runner = require("oravim.runner")
local schema = require("oravim.schema")
local api, fn = vim.api, vim.fn

local M, ctx = {}, nil

local function slug(v)
  local s = (v or ""):lower():gsub("%s+", "-"):gsub("[^%w%-_]", ""):gsub("%-+", "-")
  return s ~= "" and s or "oravim"
end

local function get_visual_selection(buf)
  local mode = fn.mode()
  local visual = mode == "v" or mode == "V" or mode == "\022"
  local s, e = fn.getpos(visual and "v" or "'<"), fn.getpos(visual and "." or "'>")
  if s[2] > e[2] or (s[2] == e[2] and s[3] > e[3]) then
    s, e = e, s
  end
  local lines = api.nvim_buf_get_lines(buf, s[2] - 1, e[2], false)
  if #lines == 0 then return nil end
  if mode == "v" then
    if #lines == 1 then
      lines[1] = lines[1]:sub(s[3], e[3])
    else
      lines[1], lines[#lines] = lines[1]:sub(s[3]), lines[#lines]:sub(1, e[3])
    end
  elseif mode == "\022" then
    local c1, c2 = math.min(s[3], e[3]), math.max(s[3], e[3])
    for i, line in ipairs(lines) do
      lines[i] = line:sub(c1, c2)
    end
  end
  return table.concat(lines, "\n")
end

function M.extract(opts)
  local buf = opts.buf or api.nvim_get_current_buf()
  local sql = opts.selection and get_visual_selection(buf)
    or table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
  return (sql and vim.trim(sql) ~= "") and sql or nil, "No SQL found"
end

local function with_conn(cb)
  if not ctx then error("oravim.query not initialized") end
  ctx.ensure_conn(cb)
end

local function remove_buffer(db, path)
  local keep = function(p)
    return p ~= path
  end
  db.buffers.list, db.buffers.tmp = vim.tbl_filter(keep, db.buffers.list), vim.tbl_filter(keep, db.buffers.tmp)
end

local function open_buffer(db, path, opts)
  if vim.bo.filetype == "oravimui" then
    local found
    for _, w in ipairs(api.nvim_list_wins()) do
      local b = api.nvim_win_get_buf(w)
      if vim.bo[b].filetype ~= "oravimui" and vim.bo[b].buftype == "" then
        found = w
        break
      end
    end
    if found then
      api.nvim_set_current_win(found)
    else
      vim.cmd("vertical " .. (ctx.config.drawer.position == "left" and "botright" or "topleft") .. " new")
    end
  end
  local dir = fn.fnamemodify(path, ":p:h")
  if dir ~= "" then fn.mkdir(dir, "p") end

  local bufnr = fn.bufnr(path)
  if bufnr ~= -1 and api.nvim_buf_is_valid(bufnr) then
    local w = fn.bufwinid(bufnr)
    if w ~= -1 then
      api.nvim_set_current_win(w)
    else
      api.nvim_set_current_buf(bufnr)
    end
  else
    vim.cmd("edit " .. fn.fnameescape(path))
    bufnr = api.nvim_get_current_buf()
  end

  local tmp = opts.is_tmp
    or vim.tbl_contains(db.buffers.tmp, path)
    or (db.tmp_dir ~= "" and path:find(db.tmp_dir, 1, true) == 1)
  vim.b[bufnr].oravim_schema, vim.b[bufnr].oravim_table, vim.b[bufnr].oravim_tmp =
    opts.schema or "", opts.table or "", tmp
  if not vim.tbl_contains(db.buffers.list, path) then db.buffers.list[#db.buffers.list + 1] = path end
  if tmp and not vim.tbl_contains(db.buffers.tmp, path) then db.buffers.tmp[#db.buffers.tmp + 1] = path end
  if #db.buffers.list == 1 then db.buffers.expanded = true end
  ctx.state.current = db
  if api.nvim_get_current_buf() == bufnr then ctx.state.active_buffer_path = path end

  vim.bo[bufnr].swapfile, vim.bo[bufnr].buflisted, vim.bo[bufnr].modifiable = false, true, true
  vim.bo[bufnr].filetype = db.filetype or ctx.config.query.filetype
  for mode, sel in pairs({ n = false, v = true }) do
    vim.keymap.set(mode, "<Plug>(OravimExecuteQuery)", function()
      M.execute({ buf = bufnr, selection = sel or nil })
    end, { buffer = bufnr, silent = true })
  end

  api.nvim_create_autocmd("BufWipeout", {
    buffer = bufnr,
    callback = function()
      remove_buffer(db, path)
      if ctx.state.active_buffer_path == path then ctx.state.active_buffer_path = nil end
      ctx.drawer.render()
    end,
  })
  if ctx.config.query.execute_on_save then
    api.nvim_create_autocmd("BufWritePost", {
      buffer = bufnr,
      callback = function()
        M.execute({ buf = bufnr })
      end,
    })
  end
  if opts.content then
    local lines = type(opts.content) == "string" and vim.split(opts.content, "\n", { plain = true }) or opts.content
    api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  end
  ctx.drawer.render()
  return bufnr
end

function M.setup(options)
  ctx = options
end

function M.open_new()
  with_conn(function(db)
    open_buffer(db, string.format("%s/%s.sql", db.tmp_dir, os.date("%H%M%S-%d%m%Y")), { content = "", is_tmp = true })
  end)
end

function M.open_table(schema_name, table_name)
  with_conn(function(db)
    local path =
      string.format("%s/%s-%s-%s.sql", db.tmp_dir, slug(db.name), slug(table_name or "query"), os.date("%Y%m%d-%H%M%S"))
    local content = (table_name and table_name ~= "")
        and ctx.config.query.default
          :gsub("{table}", table_name)
          :gsub("{schema}", schema_name or "")
          :gsub("{dbname}", db.name or "")
      or ""
    open_buffer(db, path, { content = content, is_tmp = true, schema = schema_name, table = table_name })
  end)
end

function M.open_source(schema_name, object_name, object_type)
  with_conn(function(db, conn)
    schema.get_source(conn, schema_name, object_name, object_type, function(lines, err)
      if not lines then return ctx.notify(err or "Unable to load source", vim.log.levels.ERROR) end
      local path = string.format(
        "%s/%s-%s-%s.sql",
        db.tmp_dir,
        slug(schema_name),
        slug(object_name),
        slug(object_type):gsub("%-", "_")
      )
      open_buffer(db, path, { content = lines, is_tmp = true, schema = schema_name })
    end)
  end)
end

function M.open_buffer(path)
  if not ctx then error("oravim.query not initialized") end
  local db = ctx.state.current
  if not db then return ctx.notify("No connection selected. Use :OraConnect or the drawer.", vim.log.levels.ERROR) end
  open_buffer(db, path, {})
end

function M.delete_buffer(db, path)
  local bufnr = fn.bufnr(path)
  if bufnr ~= -1 and api.nvim_buf_is_valid(bufnr) then api.nvim_buf_delete(bufnr, { force = true }) end
  remove_buffer(db, path)
  ctx.drawer.render()
end

function M.execute(opts)
  local buf = opts.buf or api.nvim_get_current_buf()
  local visual_sql = opts.selection and get_visual_selection(buf) or nil
  if opts.selection and fn.mode() ~= "n" then
    api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end
  with_conn(function(db, conn)
    local sql, err_sql = visual_sql, "No SQL found"
    if not opts.selection then
      sql, err_sql = M.extract({ buf = buf, selection = false })
    end
    if not sql or vim.trim(sql) == "" then return ctx.notify(err_sql or "No SQL to run", vim.log.levels.ERROR) end
    local use_grid = ctx.config.results and ctx.config.results.grid and ctx.config.results.grid.enabled ~= false
    ctx.results.loading()
    local start = vim.uv.hrtime()
    runner.run(conn, sql, function(ok, out, err_out)
      ctx.results.show({
        ok = ok,
        stdout = out,
        stderr = err_out,
        duration = (vim.uv.hrtime() - start) / 1e9,
        grid = use_grid,
        sql = sql,
        conn = conn,
        schema_owner = db.schema_owner,
      })
    end, { csv = use_grid })
  end)
end

function M.save_query()
  if not ctx then error("oravim.query not initialized") end
  local path = fn.input("Save as: ", ctx.config.query.saved_dir .. "/", "file")
  local ok, err = fn.writefile(api.nvim_buf_get_lines(0, 0, -1, false), path, "b")
  if ok ~= 0 then return ctx.notify("Failed to save: " .. (err or "unknown error"), vim.log.levels.ERROR) end
  ctx.state.saved.list = ctx.storage.load_saved_queries(ctx.config.query.saved_dir)
  ctx.notify(path .. " Written")
  ctx.drawer.render()
end

return M
