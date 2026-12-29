---Main Oravim module.
---@class oravim
local query = require("oravim.query")
local schema = require("oravim.schema")
local drawer = require("oravim.ui.drawer")
local results = require("oravim.results")
local runner = require("oravim.runner")
local completion = require("oravim.completion")
local storage = require("oravim.storage")
local statements = require("oravim.statements")

---@type string
local data_dir = vim.fn.stdpath("data") .. "/oravim"

---@type table
local defaults = {
    cli = "sqlplus",
    connections = {}, -- { { name = "dev", url = "user/pass@host" } }, url may be a function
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
        grid = {
            enabled = true,
            null = "∅",
            max_col_width = 40,
            max_rows = 1000,
            auto_height = 0.45,
        },
    },
}

---@type table
local config = vim.deepcopy(defaults)
---@type table
local state = {
    current = nil,
    saved = { expanded = false, list = {} },
    active_buffer_path = nil,
}

local M = {}
local lint_ns = vim.api.nvim_create_namespace("oravim_semicolon")
---@type boolean
local initialized = false

---Schedule a notification with a consistent title.
---@param msg string
---@param level? integer
local function notify(msg, level)
    vim.schedule(function()
        vim.notify(msg, level or vim.log.levels.INFO, { title = "oravim" })
    end)
end

---Ensure a directory exists.
---@param path string
local function ensure_dir(path)
    if path ~= "" and vim.fn.isdirectory(path) == 0 then
        vim.fn.mkdir(path, "p")
    end
end

---Load saved queries from disk into state.
local function load_saved_queries()
    state.saved.list = storage.load_saved_queries(config.query.saved_dir)
end

---Create required data directories and refresh saved queries.
local function ensure_paths()
    ensure_dir(data_dir)
    ensure_dir(config.query.tmp_dir)
    ensure_dir(config.query.saved_dir)
    load_saved_queries()
end

---Parse schema owner from a connection string.
---@param url? string
---@return string
---@return string|nil
local function parse_schema_owner(url)
    local username = vim.trim((url or ""):match("^(.-)/") or "")
    if username == "" then
        return "", "unable to parse schema owner from connection string"
    end
    return username:upper()
end

---Build a user@db display string (without password) from a connection string.
---@param url? string
---@return string
local function get_db_string(url)
    local username = vim.trim((url or ""):match("^(.-)/") or "")
    local db_name = vim.trim((url or ""):match("@(.-)$") or "")
    if username ~= "" and db_name ~= "" then
        return username .. "@" .. db_name
    end
    return vim.trim(url or "")
end

---Create a new internal database entry for a connection definition.
---@param def { url: string }
---@return table
local function upsert_db(def)
    return {
        name = get_db_string(def.url),
        url = def.url,
        conn = nil,
        conn_error = "",
        schema_owner = "",
        buffers = { expanded = false, list = {}, tmp = {} },
        schemas = { expanded = false, list = {}, items = {}, loaded = false, loading = false },
        tmp_dir = config.query.tmp_dir,
        filetype = config.query.filetype,
    }
end

---Resolve and validate a connection definition, updating current state.
---@param def { url: string }
---@param cb fun(db: table|nil, err?: string)
local function set_current(def, cb)
    if not def or not def.url then
        cb(nil, "missing connection definition")
        return
    end

    local db = upsert_db(def)
    local trimmed = vim.trim(def.url)
    if trimmed == "" then
        cb(nil, "empty connection string")
        return
    end

    local bin = config.cli
    if vim.fn.executable(bin) ~= 1 then
        cb(nil, string.format("%s not found on PATH", bin))
        return
    end

    local schema_owner, schema_err = parse_schema_owner(trimmed)
    if schema_owner == "" then
        cb(nil, schema_err)
        return
    end

    local built = {
        url = trimmed,
        conn_string = trimmed,
        cli = bin,
        name = db.name,
    }

    runner.ping(built, function(ok, out, err_out)
        if not ok then
            local message = err_out ~= "" and err_out or out
            db.conn_error = message ~= "" and message or "unable to connect"
            db.conn = nil
            cb(nil, db.conn_error)
            return
        end

        db.conn = built
        db.conn_error = ""
        db.name = built.name
        db.schema_owner = schema_owner
        state.current = db
        cb(db)
    end)
end

---Configure the plugin and initialize UI integrations.
---@param opts? table
function M.setup(opts)
    config = vim.tbl_deep_extend("force", defaults, opts or {})
    ensure_paths()

    local drawer_ctx = {
        config = config,
        state = state,
        schema = schema,
        query = query,
        connect = set_current,
        notify = notify,
        storage = storage,
    }
    local query_ctx = {
        config = config,
        state = state,
        notify = notify,
        results = results,
        connect = set_current,
        drawer = drawer,
        storage = storage,
    }
    local completion_ctx = {
        config = config,
        state = state,
        schema = schema,
        notify = notify,
    }
    local results_ctx = {
        config = config,
        notify = notify,
    }

    results.setup(results_ctx)
    drawer.setup(drawer_ctx)
    query.setup(query_ctx)
    completion.setup(completion_ctx)

    local active_group = vim.api.nvim_create_augroup("oravim_active_buffer", { clear = true })
    vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
        group = active_group,
        callback = function()
            local buf = vim.api.nvim_get_current_buf()
            if not (buf and vim.api.nvim_buf_is_valid(buf)) then
                return
            end
            local ft = vim.bo[buf].filetype
            if ft == "oravimui" or ft == "oravimout" then
                return
            end
            local db = state.current
            local path = vim.api.nvim_buf_get_name(buf)
            if db and path ~= "" and vim.tbl_contains(db.buffers.list, path) then
                if state.active_buffer_path ~= path then
                    state.active_buffer_path = path
                    drawer.render()
                end
                return
            end
            if state.active_buffer_path ~= nil then
                state.active_buffer_path = nil
                drawer.render()
            end
        end,
    })

    local comp_group = vim.api.nvim_create_augroup("oravim_completion", { clear = true })
    vim.api.nvim_create_autocmd("FileType", {
        group = comp_group,
        pattern = config.query.filetype,
        callback = function()
            vim.bo.omnifunc = "v:lua.require'oravim.completion'.omnifunc"
        end,
    })
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].filetype == config.query.filetype then
            vim.bo[buf].omnifunc = "v:lua.require'oravim.completion'.omnifunc"
        end
    end

    local filetypes = { sql = true, plsql = true, [config.query.filetype] = true }
    vim.diagnostic.reset(lint_ns)
    local lint_group = vim.api.nvim_create_augroup("oravim_semicolon", { clear = true })
    if config.query.check_semicolon then
        local function check(buf)
            if not (vim.api.nvim_buf_is_valid(buf)
                and vim.api.nvim_buf_is_loaded(buf)
                and filetypes[vim.bo[buf].filetype]
                and vim.bo[buf].buftype == "") then
                return
            end
            local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            local items = {}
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

        vim.api.nvim_create_autocmd("FileType", {
            group = lint_group,
            pattern = vim.tbl_keys(filetypes),
            callback = function(ev)
                check(ev.buf)
            end,
        })
        vim.api.nvim_create_autocmd({ "BufEnter", "InsertLeave", "TextChanged" }, {
            group = lint_group,
            callback = function(ev)
                check(ev.buf)
            end,
        })
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            check(buf)
        end
    end

    initialized = true
end

---Return the active configuration table.
---@return table
function M.get_config()
    return config
end

---Connect to a database using a sqlplus connection string.
---@param arg string
function M.connect(arg)
    if not initialized then
        M.setup()
    end
    if not arg or vim.trim(arg) == "" then
        notify("Connection string required", vim.log.levels.ERROR)
        return
    end

    local def = { url = arg }
    set_current(def, function(current, err)
        if not current then
            notify(err or "Unable to connect", vim.log.levels.ERROR)
            return
        end

        notify("Connected to -> " .. current.name)
        M.show_ui()
    end)
end

---Pick one of the configured connections, or prompt for a connection string.
function M.select_connection()
    if not initialized then
        M.setup()
    end
    if #config.connections == 0 then
        vim.ui.input({ prompt = "Oracle connection (user/password@host): " }, function(input)
            if input and vim.trim(input) ~= "" then
                M.connect(input)
            end
        end)
        return
    end
    vim.ui.select(config.connections, {
        prompt = "Oracle connection",
        format_item = function(item)
            return item.name
        end,
    }, function(item)
        if item then
            local url = type(item.url) == "function" and item.url() or item.url
            M.connect(url)
        end
    end)
end

---Execute the current buffer or selection.
---@param opts? { buf?: integer, selection?: boolean }
function M.run(opts)
    if not initialized then
        M.setup()
    end
    query.execute(opts or {})
end

---Save the current results buffer to a temp file and open it.
function M.save_results()
    if not initialized then
        M.setup()
    end
    results.save_to_temp()
end

---Open the drawer UI.
function M.show_ui()
    if not initialized then
        M.setup()
    end
    drawer.open()
end

---Toggle the drawer UI.
function M.toggle_ui()
    if not initialized then
        M.setup()
    end
    drawer.toggle()
end

---List schemas for the current connection.
---@param cb fun(list?: string[]|nil, err?: string)
function M.list_schemas(cb)
    local db = state.current
    if not db then
        cb(nil, "no connection")
        return
    end
    if not db.schema_owner or db.schema_owner == "" then
        cb(nil, "schema owner not set")
        return
    end
    cb({ db.schema_owner })
end

---List tables for a schema.
---@param schema_name string
---@param cb fun(list?: string[]|nil, err?: string)
function M.list_tables(schema_name, cb)
    local db = state.current
    if not db then
        cb(nil, "no connection")
        return
    end
    schema.list_tables(db.conn, schema_name, cb)
end

return M
