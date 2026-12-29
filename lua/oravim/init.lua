local query = require("oravim.query")
local schema = require("oravim.schema")
local drawer = require("oravim.ui.drawer")
local results = require("oravim.results")
local runner = require("oravim.runner")
local completion = require("oravim.completion")
local storage = require("oravim.storage")
local statements = require("oravim.statements")

local api, fn = vim.api, vim.fn
local data_dir = fn.stdpath("data") .. "/oravim"
local defaults = {
  cli = "sqlplus",
  connections = {},
  drawer = { width = 40, position = "left" },
  use_nerd_fonts = true,
  max_completion_items = 500,
  query = {
    filetype = "plsql",
    check_semicolon = true,
    default = "SELECT * FROM {table};",
    new_query = "",
    execute_on_save = false,
    tmp_dir = "/tmp/oravim",
    tmp_saved_dir = "/tmp/oravim/saved",
    saved_dir = data_dir .. "/saved_queries",
  },
  results = {
    focus_on_execute = false,
    grid = { enabled = true, null = "∅", max_col_width = 40, max_rows = 1000, auto_height = 0.45 },
  },
}

local config = vim.deepcopy(defaults)
local state = { current = nil, saved = { expanded = false, list = {} }, active_buffer_path = nil }
local lint_ns = api.nvim_create_namespace("oravim_semicolon")
local initialized, M = false, {}

local function notify(msg, level)
  vim.schedule(function()
    vim.notify(msg, level or vim.log.levels.INFO, { title = "oravim" })
  end)
end

local function set_current(def, cb)
  local raw = def and def.url and vim.trim(def.url) or ""
  if raw == "" then return cb(nil, def and def.url and "empty connection string" or "missing connection definition") end
  if fn.executable(config.cli) ~= 1 then return cb(nil, config.cli .. " not found on PATH") end
  local user, host = vim.trim(raw:match("^(.-)/") or ""), vim.trim(raw:match("@(.-)$") or "")
  if user == "" then return cb(nil, "unable to parse schema owner from connection string") end

  local name = host ~= "" and (user .. "@" .. host) or raw
  local built = { url = raw, conn_string = raw, cli = config.cli, name = name }
  runner.ping(built, function(ok, out, err_out)
    if not ok then
      local msg = err_out ~= "" and err_out or out
      return cb(nil, msg ~= "" and msg or "unable to connect")
    end
    state.current = {
      name = name,
      url = def.url,
      conn = built,
      conn_error = "",
      schema_owner = user:upper(),
      buffers = { expanded = false, list = {}, tmp = {} },
      schemas = { expanded = false, list = {}, items = {}, loaded = false, loading = false },
      tmp_dir = config.query.tmp_dir,
      filetype = config.query.filetype,
    }
    cb(state.current)
  end)
end

function M.setup(opts)
  config = vim.tbl_deep_extend("force", defaults, opts or {})
  for _, dir in ipairs({ data_dir, config.query.tmp_dir, config.query.saved_dir }) do
    if dir ~= "" then fn.mkdir(dir, "p") end
  end
  state.saved.list = storage.load_saved_queries(config.query.saved_dir)

  local function ensure_conn(cb)
    local db = state.current
    if not db then
      notify("No connection selected. Use :OraConnect or the drawer.", vim.log.levels.ERROR)
      return
    end
    if db.conn then return cb(db, db.conn) end
    set_current({ name = db.url, url = db.url }, function(cur, err)
      if not cur then return notify(err or "Unable to connect", vim.log.levels.ERROR) end
      cb(cur, cur.conn)
    end)
  end

  local ctx = {
    config = config,
    state = state,
    schema = schema,
    query = query,
    results = results,
    drawer = drawer,
    storage = storage,
    connect = set_current,
    ensure_conn = ensure_conn,
    notify = notify,
  }
  for _, mod in ipairs({ results, drawer, query, completion }) do
    mod.setup(ctx)
  end

  local grp = api.nvim_create_augroup("oravim_core", { clear = true })
  local omni = "v:lua.require'oravim.completion'.omnifunc"
  local fts = { sql = true, plsql = true, [config.query.filetype] = true }
  vim.diagnostic.reset(lint_ns)

  local function on_buf(buf)
    if not (api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(buf)) then return end
    local ft = vim.bo[buf].filetype
    if ft == config.query.filetype then vim.bo[buf].omnifunc = omni end
    if config.query.check_semicolon and fts[ft] and vim.bo[buf].buftype == "" then
      local lines, items = api.nvim_buf_get_lines(buf, 0, -1, false), {}
      for _, m in ipairs(statements.missing(lines)) do
        local text = lines[m.line] or ""
        items[#items + 1] = {
          lnum = m.line - 1,
          col = #text:match("^%s*"),
          end_col = #text,
          severity = vim.diagnostic.severity.WARN,
          source = "oravim",
          message = m.message,
        }
      end
      vim.diagnostic.set(lint_ns, buf, items)
    end
    if buf ~= api.nvim_get_current_buf() or ft == "oravimui" or ft == "oravimout" then return end
    local db, path = state.current, api.nvim_buf_get_name(buf)
    local active = (db and path ~= "" and vim.tbl_contains(db.buffers.list, path)) and path or nil
    if state.active_buffer_path ~= active then
      state.active_buffer_path = active
      drawer.render()
    end
  end

  api.nvim_create_autocmd({ "FileType", "BufEnter", "WinEnter", "InsertLeave", "TextChanged" }, {
    group = grp,
    callback = function(ev)
      on_buf(ev.buf)
    end,
  })
  for _, buf in ipairs(api.nvim_list_bufs()) do
    on_buf(buf)
  end
  initialized = true
end

function M.get_config()
  return config
end

local function init()
  if not initialized then M.setup() end
end

function M.connect(arg)
  init()
  if not arg or vim.trim(arg) == "" then return notify("Connection string required", vim.log.levels.ERROR) end
  set_current({ url = arg }, function(cur, err)
    if not cur then return notify(err or "Unable to connect", vim.log.levels.ERROR) end
    notify("Connected to -> " .. cur.name)
    drawer.open()
  end)
end

function M.select_connection()
  init()
  if #config.connections == 0 then
    return vim.ui.input({ prompt = "Oracle connection (user/password@host): " }, function(input)
      if input and vim.trim(input) ~= "" then M.connect(input) end
    end)
  end
  vim.ui.select(config.connections, {
    prompt = "Oracle connection",
    format_item = function(i)
      return i.name
    end,
  }, function(i)
    if i then M.connect(type(i.url) == "function" and i.url() or i.url) end
  end)
end

function M.run(opts)
  init()
  query.execute(opts or {})
end
function M.save_results()
  init()
  results.save_to_temp()
end
function M.show_ui()
  init()
  drawer.open()
end
function M.toggle_ui()
  init()
  drawer.toggle()
end

function M.list_schemas(cb)
  local db = state.current
  if not db or not db.schema_owner or db.schema_owner == "" then
    return cb(nil, db and "schema owner not set" or "no connection")
  end
  cb({ db.schema_owner })
end

function M.list_tables(schema_name, cb)
  if not state.current then return cb(nil, "no connection") end
  schema.list_tables(state.current.conn, schema_name, cb)
end

return M
