---Headless Neovim test suite for oravim.nvim.
---Run unit tests:
---  nvim --headless -u NONE -l tests/run.lua
---Run with live Oracle Docker DB:
---  ORAVIM_TEST_URL="oravim/oravim@localhost:1521/FREEPDB1" nvim --headless -u NONE -l tests/run.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
vim.cmd("runtime plugin/oravim.lua")

local passed, failed = 0, 0

local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("PASS: " .. name)
    else
        failed = failed + 1
        print("FAIL: " .. name .. "\n  " .. tostring(err))
    end
end

local function eq(actual, expected, msg)
    if not vim.deep_equal(actual, expected) then
        error(string.format("%s\n  expected: %s\n  actual:   %s", msg or "not equal", vim.inspect(expected), vim.inspect(actual)), 2)
    end
end

local function truthy(val, msg)
    if not val then
        error(msg or "expected truthy value", 2)
    end
end

local function wait_for(pred, timeout_ms, label)
    local ok = vim.wait(timeout_ms or 10000, pred, 50)
    if not ok then
        error("timed out waiting for: " .. (label or "condition"), 2)
    end
end

-- ============================================================================
-- 1. Plugin entry & keymaps
-- ============================================================================

test("plugin registers commands and no global keymaps", function()
    local cmds = vim.api.nvim_get_commands({})
    truthy(cmds.OraConnect, "OraConnect missing")
    truthy(cmds.OraToggle, "OraToggle missing")
    truthy(cmds.OraSave, "OraSave missing")
    truthy(cmds.OraResultsSave, "OraResultsSave missing")
    eq(vim.fn.maparg("<F8>", "n"), "", "<F8> should not be mapped globally")
    eq(vim.fn.maparg("<F8>", "v"), "", "<F8> visual should not be mapped globally")
    eq(vim.fn.maparg("<space>pp", "n"), "", "<space>pp should not be mapped globally")
end)

-- ============================================================================
-- 2. Statement semicolon diagnostics
-- ============================================================================

local statements = require("oravim.statements")

test("statements: valid SQL produces no diagnostics", function()
    eq(statements.missing({
        "SELECT * FROM dual;",
        "",
        "-- comment without semicolon",
        "/* block comment",
        "   still comment */",
        "SELECT 1 FROM dual;",
    }), {})
end)

test("statements: detects missing semicolon at EOF and between statements", function()
    local res = statements.missing({
        "SELECT * FROM emp",
        "SELECT * FROM dept",
    })
    eq(#res, 2)
    eq(res[1].line, 1)
    eq(res[2].line, 2)
end)

test("statements: ignores sqlplus commands like DESC and SET", function()
    eq(statements.missing({
        "SET SERVEROUTPUT ON",
        "DESC emp",
        "SELECT 1 FROM dual;",
    }), {})
end)

test("statements: handles PL/SQL blocks and q-quoted strings", function()
    eq(statements.missing({
        "BEGIN",
        "  DBMS_OUTPUT.PUT_LINE(q'[hello; world]');",
        "END;",
        "/",
    }), {})
    local bad = statements.missing({
        "BEGIN",
        "  NULL",
        "END",
    })
    eq(#bad, 1)
    eq(bad[1].line, 3)
end)

-- ============================================================================
-- 3. CSV & DESC Grid parser / renderer
-- ============================================================================

local grid = require("oravim.grid")
grid.setup({ null = "∅", max_col_width = 20, max_rows = 100, auto_height = 0.45 })

test("grid: parses CSV with NULLs, numbers, quoted commas and newlines", function()
    local raw = table.concat({
        '"ID","NAME","NOTE"',
        '1,"Alice, A","line1',
        'line2"',
        '2,"Bob",',
        "",
        "2 rows selected.",
    }, "\n")
    local blocks = grid.parse(raw)
    eq(#blocks, 1)
    eq(blocks[1].kind, "table")
    eq(blocks[1].names, { "ID", "NAME", "NOTE" })
    eq(#blocks[1].rows, 2)
    eq(blocks[1].numeric, { true, false, false })
    eq(blocks[1].rows[1][2].text, "Alice, A")
    eq(blocks[1].rows[1][3].text, "line1\nline2")
    eq(blocks[1].rows[2][3].text, "")
end)

test("grid: parses multi-result output and DESC fixed-width table", function()
    local raw = table.concat({
        '"A"',
        '1',
        "",
        "1 row selected.",
        "",
        " Name                                      Null?    Type",
        " ----------------------------------------- -------- ----------------------------",
        " ID                                        NOT NULL NUMBER",
        " NAME                                               VARCHAR2(50)",
        "",
        '"B","C"',
        '10,"ok"',
        "",
        "1 row selected.",
    }, "\n")
    local blocks = grid.parse(raw)
    eq(#blocks, 3)
    eq(blocks[1].kind, "table")
    eq(blocks[2].kind, "table")
    eq(blocks[2].names, { "Name", "Null?", "Type" })
    eq(#blocks[2].rows, 2)
    eq(blocks[3].kind, "table")
    eq(blocks[3].names, { "B", "C" })
end)

test("grid: extract_tables parses FROM, comma joins, JOINs, and schema.table", function()
    local refs = grid.extract_tables(
        "SELECT e.id, d.name FROM emp e, hr.dept d LEFT JOIN roles r ON r.id = e.role_id WHERE e.id > 0;",
        "ORAVIM"
    )
    eq(refs, {
        { owner = "ORAVIM", table = "ROLES" },
        { owner = "ORAVIM", table = "EMP" },
        { owner = "HR", table = "DEPT" },
    })
end)

test("grid: renders into buffer with NULL symbol, summary winbar, and error handling", function()
    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    grid.show(buf, win, {
        ok = true,
        stdout = '"ID","NAME"\n1,"Alice"\n2,\n\n2 rows selected.\n',
        stderr = "",
        duration = 0.042,
    })
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    truthy(lines[1]:find("ID", 1, true) and lines[1]:find("NAME", 1, true), "header missing")
    truthy(lines[4]:find("∅", 1, true), "NULL symbol missing")
    truthy(vim.wo[win].winbar:find("2 rows", 1, true), "winbar summary missing")

    grid.show(buf, win, {
        ok = true,
        stdout = "ERROR at line 1:\nORA-00942: table or view does not exist\n",
        stderr = "",
        duration = 0.01,
    })
    truthy(vim.wo[win].winbar:find("ORA-00942", 1, true), "error winbar missing")
    vim.api.nvim_buf_delete(buf, { force = true })
end)

test("grid: zA toggles showing all rows when capped by max_rows", function()
    grid.setup({ max_rows = 2 })
    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    grid.show(buf, win, {
        ok = true,
        stdout = '"ID"\n1\n2\n3\n4\n\n4 rows selected.\n',
        stderr = "",
        duration = 0.01,
    })
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    truthy(lines[#lines]:find("showing 2 of 4 rows", 1, true), "expected truncated footer: " .. lines[#lines])

    vim.api.nvim_feedkeys("zA", "mx", false)
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    truthy(lines[#lines]:find("4 rows", 1, true) and not lines[#lines]:find("showing", 1, true), "zA did not expand rows: " .. lines[#lines])

    vim.api.nvim_feedkeys("zA", "mx", false)
    lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    truthy(lines[#lines]:find("showing 2 of 4 rows", 1, true), "zA did not collapse rows: " .. lines[#lines])

    vim.api.nvim_buf_delete(buf, { force = true })
    grid.setup({ max_rows = 100 })
end)

test("grid: K float renders column metadata (default, constraints, indexes, comment) and highlights", function()
    local schema = require("oravim.schema")
    local orig = schema.list_column_details
    schema.list_column_details = function(_, _, _, cb)
        cb({
            EMP = {
                DEPT_ID = {
                    table = "EMP",
                    column = "DEPT_ID",
                    type = "NUMBER(10)",
                    nullable = false,
                    default = "10",
                    constraints = "FK -> DEPT.ID (FK_EMP_DEPT)",
                    indexes = "IDX_EMP_DEPT",
                    comment = "Department foreign key",
                },
            },
        })
    end

    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    grid.show(buf, win, {
        ok = true,
        stdout = '"DEPT_ID"\n10\n\n1 row selected.\n',
        stderr = "",
        duration = 0.01,
        sql = "SELECT dept_id FROM emp;",
        conn = { conn_string = "mock_k_test" },
        schema_owner = "HR",
    })
    vim.api.nvim_feedkeys("K", "mx", false)
    local fbuf = vim.api.nvim_get_current_buf()
    local text = table.concat(vim.api.nvim_buf_get_lines(fbuf, 0, -1, false), "\n")
    truthy(text:find("EMP.DEPT_ID  NUMBER(10)  NOT NULL", 1, true), "header missing:\n" .. text)
    truthy(text:find("Default:     10", 1, true), "default missing:\n" .. text)
    truthy(text:find("Constraints: FK -> DEPT.ID (FK_EMP_DEPT)", 1, true), "constraints missing:\n" .. text)
    truthy(text:find("Indexes:     IDX_EMP_DEPT", 1, true), "indexes missing:\n" .. text)
    truthy(text:find("Department foreign key", 1, true), "comment missing:\n" .. text)
    truthy(text:find("10", 1, true), "cell value missing:\n" .. text)

    vim.cmd("close")
    vim.api.nvim_buf_delete(buf, { force = true })
    schema.list_column_details = orig
end)

-- ============================================================================
-- 4. Connections picker & healthcheck
-- ============================================================================

local oravim = require("oravim")

test("connections picker uses vim.ui.select and supports function urls", function()
    local chosen_url = nil
    local orig_select = vim.ui.select
    local orig_connect = oravim.connect

    oravim.setup({
        connections = {
            { name = "dev", url = function() return "u/p@dev" end },
        },
    })
    vim.ui.select = function(items, _, cb)
        eq(#items, 1)
        eq(items[1].name, "dev")
        cb(items[1])
    end
    oravim.connect = function(url)
        chosen_url = url
    end

    oravim.select_connection()
    vim.ui.select = orig_select
    oravim.connect = orig_connect

    eq(chosen_url, "u/p@dev")
end)

test("healthcheck runs without error", function()
    local messages = {}
    local orig = {
        start = vim.health.start,
        ok = vim.health.ok,
        warn = vim.health.warn,
        error = vim.health.error,
    }
    vim.health.start = function(m) messages[#messages + 1] = "start:" .. m end
    vim.health.ok = function(m) messages[#messages + 1] = "ok:" .. m end
    vim.health.warn = function(m) messages[#messages + 1] = "warn:" .. m end
    vim.health.error = function(m) messages[#messages + 1] = "error:" .. m end

    require("oravim.health").check()

    vim.health.start = orig.start
    vim.health.ok = orig.ok
    vim.health.warn = orig.warn
    vim.health.error = orig.error

    truthy(#messages >= 2, "expected healthcheck messages")
    eq(messages[1], "start:oravim")
end)

-- ============================================================================
-- 5. Live Oracle Docker end-to-end tests (when ORAVIM_TEST_URL is set)
-- ============================================================================

local live_url = vim.env.ORAVIM_TEST_URL
if live_url and live_url ~= "" then
    local results = require("oravim.results")
    local completion = require("oravim.completion")

    oravim.setup({
        results = {
            focus_on_execute = false,
            grid = { enabled = true, null = "∅" },
        },
    })

    local function run_sql_in_buf(sql_lines)
        local buf = vim.api.nvim_create_buf(true, false)
        vim.bo[buf].filetype = "plsql"
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, sql_lines)
        vim.api.nvim_win_set_buf(0, buf)

        local done = false
        local orig_show = results.show
        results.show = function(res)
            local ret = orig_show(res)
            done = true
            return ret
        end

        oravim.run({ buf = buf })
        wait_for(function() return done end, 15000, "query execution")
        results.show = orig_show

        local rbuf = results.get_buffer()
        local out_lines = rbuf and vim.api.nvim_buf_get_lines(rbuf, 0, -1, false) or {}
        local rwin
        for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_buf(w) == rbuf then
                rwin = w
            end
        end
        local winbar = rwin and vim.wo[rwin].winbar or ""
        return out_lines, winbar, buf
    end

    test("live Oracle: connect and seed tables", function()
        local connected = false
        oravim.connect(live_url)
        wait_for(function()
            local ok_list = false
            oravim.list_schemas(function(list)
                if list and #list > 0 then
                    ok_list = true
                end
            end)
            connected = ok_list
            return connected
        end, 15000, "OraConnect")

        local setup_sql = {
            "BEGIN",
            "  EXECUTE IMMEDIATE 'DROP TABLE oravim_test_emp';",
            "EXCEPTION WHEN OTHERS THEN NULL;",
            "END;",
            "/",
            "CREATE TABLE oravim_test_emp (id NUMBER NOT NULL, name VARCHAR2(50), note VARCHAR2(100));",
            "COMMENT ON COLUMN oravim_test_emp.name IS 'Employee full name';",
            "INSERT INTO oravim_test_emp VALUES (1, 'Alice, A', 'hello');",
            "INSERT INTO oravim_test_emp VALUES (2, 'Bob', NULL);",
            "COMMIT;",
        }
        local _, winbar = run_sql_in_buf(setup_sql)
        truthy(not winbar:find("ORA-", 1, true), "seed failed: " .. winbar)
    end)

    test("live Oracle: CSV grid renders aligned table with NULL symbol", function()
        local lines, winbar = run_sql_in_buf({
            "SELECT id, name, note FROM oravim_test_emp ORDER BY id;",
        })
        local text = table.concat(lines, "\n")
        truthy(text:find("ID", 1, true) and text:find("Alice, A", 1, true), "missing row data:\n" .. text)
        truthy(text:find("∅", 1, true), "missing NULL symbol:\n" .. text)
        truthy(winbar:find("2 rows", 1, true), "unexpected winbar: " .. winbar)
    end)

    test("live Oracle: multi-result + DESC in same run", function()
        local lines, winbar = run_sql_in_buf({
            "SELECT id FROM oravim_test_emp ORDER BY id;",
            "DESC oravim_test_emp",
        })
        local text = table.concat(lines, "\n")
        truthy(text:find("ORAVIM_TEST_EMP", 1, true) or text:find("VARCHAR2", 1, true), "missing DESC output:\n" .. text)
        truthy(winbar:find("2 results", 1, true), "expected 2 results in winbar: " .. winbar)
    end)

    test("live Oracle: missing semicolon shows diagnostic AND lets sqlplus fail", function()
        local lines, winbar, buf = run_sql_in_buf({
            "SELECT id FROM oravim_test_emp",
            "SELECT name FROM oravim_test_emp;",
        })
        local diags = vim.diagnostic.get(buf)
        truthy(#diags >= 1, "expected missing semicolon diagnostic")
        local text = table.concat(lines, "\n")
        truthy(text:find("ORA-", 1, true) or winbar:find("ORA-", 1, true), "expected ORA- error from sqlplus:\n" .. text)
    end)

    test("live Oracle: schema listing and completion", function()
        local tables
        oravim.list_tables("ORAVIM", function(list)
            tables = list
        end)
        wait_for(function() return tables ~= nil end, 10000, "list_tables")
        truthy(vim.tbl_contains(tables, "ORAVIM_TEST_EMP"), "ORAVIM_TEST_EMP not in tables: " .. vim.inspect(tables))

        local got_items
        completion.collect({
            base = "ORAVIM_TEST",
            line = "SELECT * FROM ORAVIM_TEST",
            col = 25,
            schedule = false,
            on_update = function()
                got_items = completion.collect({
                    base = "ORAVIM_TEST",
                    line = "SELECT * FROM ORAVIM_TEST",
                    col = 25,
                    schedule = false,
                })
            end,
        })
        wait_for(function() return got_items ~= nil and #got_items > 0 end, 10000, "completion")
        local words = vim.tbl_map(function(i) return i.word end, got_items)
        truthy(vim.tbl_contains(words, "ORAVIM_TEST_EMP"), "completion missing ORAVIM_TEST_EMP")
    end)

    test("live Oracle: K float fetches and caches column type and comment", function()
        run_sql_in_buf({
            "SELECT id, name, note FROM oravim_test_emp ORDER BY id;",
        })
        local rbuf = results.get_buffer()
        local rwin
        for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_buf(w) == rbuf then
                rwin = w
            end
        end
        vim.api.nvim_set_current_win(rwin)
        -- Move to the NAME column on the first data row using the grid's `w` mapping and press `K`
        vim.cmd("normal w")
        vim.api.nvim_feedkeys("K", "mx", false)

        local float_buf
        wait_for(function()
            local cur = vim.api.nvim_get_current_buf()
            if cur == rbuf then
                return false
            end
            local lines = vim.api.nvim_buf_get_lines(cur, 0, -1, false)
            local text = table.concat(lines, "\n")
            if text:find("Employee full name", 1, true) then
                float_buf = cur
                return true
            end
            return false
        end, 10000, "K column metadata float")

        local flines = table.concat(vim.api.nvim_buf_get_lines(float_buf, 0, -1, false), "\n")
        truthy(flines:find("ORAVIM_TEST_EMP.NAME", 1, true), "missing table.column: " .. flines)
        truthy(flines:find("VARCHAR2(50)", 1, true), "missing data type: " .. flines)
        truthy(flines:find("Employee full name", 1, true), "missing column comment: " .. flines)
        truthy(flines:find("Alice, A", 1, true), "missing cell value: " .. flines)
        vim.cmd("close")
    end)

    test("live Oracle: raw output mode (grid disabled)", function()
        oravim.setup({ results = { grid = { enabled = false } } })
        -- Reconnect since setup keeps state.current
        local lines = run_sql_in_buf({ "SELECT 1 AS num FROM dual;" })
        local text = table.concat(lines, "\n")
        truthy(text:find("NUM", 1, true) and text:find("1", 1, true), "raw output missing:\n" .. text)
    end)
else
    print("SKIP: live Oracle tests (set ORAVIM_TEST_URL to run)")
end

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
    vim.cmd("cq 1")
end
