---Grid view: parses sqlplus CSV (and DESC) output and renders aligned, navigable tables.
---@class oravim.grid
local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("oravim_grid")
local group = api.nvim_create_augroup("oravim_grid", { clear = true })
local SEP = " │ "

---@type table
local opts = { null = "∅", max_col_width = 40, max_rows = 1000, auto_height = 0.45 }

---@type table<integer, table> state per results buffer
local states = {}

---@type table<string, table<string, table>> cached column metadata per "conn|OWNER.TABLE"
local col_cache = {}

local stop_keywords = {
    WHERE = true, GROUP = true, ORDER = true, HAVING = true, UNION = true,
    MINUS = true, INTERSECT = true, JOIN = true, LEFT = true, RIGHT = true,
    INNER = true, FULL = true, CROSS = true, CONNECT = true, START = true,
    FETCH = true, OFFSET = true, ON = true, SET = true, VALUES = true,
}

---Extract referenced { owner, table } pairs from FROM / JOIN clauses in SQL.
---@param sql? string
---@param default_owner? string
---@return { owner: string, table: string }[]
function M.extract_tables(sql, default_owner)
    if not sql or sql == "" then
        return {}
    end
    local cleaned = sql
        :gsub("/%*.-%*/", " ")
        :gsub("%-%-[^\n]*", " ")
        :gsub("''", " ")
        :gsub("'[^']*'", " ")

    local refs, seen = {}, {}
    local function add(token)
        if not token or token == "" then
            return
        end
        local raw_owner, raw_table = token:match("^([^%.]+)%.([^%.]+)$")
        local tbl = (raw_table or token):gsub('"', ""):upper()
        if tbl == "" or tbl == "DUAL" or tbl == "SELECT" or stop_keywords[tbl] then
            return
        end
        local owner = (raw_owner and raw_owner ~= "" and raw_owner:gsub('"', ""):upper())
            or (default_owner and default_owner:upper())
            or ""
        if owner == "" then
            return
        end
        local key = owner .. "." .. tbl
        if not seen[key] then
            seen[key] = true
            refs[#refs + 1] = { owner = owner, table = tbl }
        end
    end

    local upper = cleaned:upper()
    for token in upper:gmatch("%f[%w_]JOIN%s+([%w_#$%.%\"]+)") do
        add(token)
    end
    for list in upper:gmatch("%f[%w_]FROM%s+([^;%(%)]+)") do
        -- Stop at the first SQL clause keyword
        local cut = #list
        for pos, word in list:gmatch("()([%a_][%w_$#]*)") do
            if stop_keywords[word] then
                cut = pos - 1
                break
            end
        end
        local clause = list:sub(1, cut)
        for chunk in clause:gmatch("[^,]+") do
            local token = chunk:match("^%s*([%w_#$%.%\"]+)")
            add(token)
        end
    end
    return refs
end

local function set_highlights()
    local links = {
        OravimGridHeader = "Title",
        OravimGridBorder = "NonText",
        OravimGridNull = "Comment",
        OravimGridNumber = "Number",
        OravimGridFooter = "Comment",
        OravimGridOk = "DiagnosticOk",
        OravimGridError = "DiagnosticError",
    }
    for name, link in pairs(links) do
        api.nvim_set_hl(0, name, { link = link, default = true })
    end
end

---@param user? table
function M.setup(user)
    opts = vim.tbl_extend("force", opts, user or {})
    set_highlights()
    api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
end

-- ---------------------------------------------------------------- parsing

---@class oravim.Cell
---@field text string raw value ("" is NULL in Oracle)
---@field quoted boolean

---Parse one CSV record starting at pos. Quoted fields may contain newlines.
---@param s string
---@param pos integer
---@return oravim.Cell[]|nil record nil when the text is not valid CSV
---@return integer next_pos
local function parse_record(s, pos)
    local record, len = {}, #s
    while true do
        if s:sub(pos, pos) == '"' then
            local parts, from = {}, pos + 1
            while true do
                local q = s:find('"', from, true)
                if not q then
                    return nil, pos
                end
                parts[#parts + 1] = s:sub(from, q - 1)
                if s:sub(q + 1, q + 1) ~= '"' then
                    pos = q + 1
                    break
                end
                parts[#parts + 1] = '"'
                from = q + 2
            end
            record[#record + 1] = { text = table.concat(parts), quoted = true }
        else
            local stop = s:find("[,\n]", pos) or len + 1
            record[#record + 1] = { text = vim.trim(s:sub(pos, stop - 1)), quoted = false }
            pos = stop
        end
        local ch = s:sub(pos, pos)
        if ch == "," then
            pos = pos + 1
        elseif ch == "\n" or ch == "" then
            return record, pos + 1
        else
            return nil, pos
        end
    end
end

local function line_at(s, pos)
    local stop = s:find("\n", pos, true) or #s + 1
    return s:sub(pos, stop - 1), stop + 1
end

local function is_feedback(line)
    return line:match("^%s*%d+ rows? selected%.%s*$") ~= nil
        or line:match("^%s*no rows selected%s*$") ~= nil
end

---Skip blank lines; report whether a feedback line (or the end) comes next.
---@return boolean at_end, integer pos_after
local function feedback_after(s, pos)
    while pos <= #s do
        local line, after = line_at(s, pos)
        if is_feedback(line) then
            return true, after
        elseif line:match("%S") then
            return false, pos
        end
        pos = after
    end
    return true, pos
end

local function parse_csv_table(s, pos)
    local header, after = parse_record(s, pos)
    if not header then
        return nil
    end
    for _, cell in ipairs(header) do
        if not cell.quoted then
            return nil
        end
    end
    local rows = {}
    pos = after
    while pos <= #s do
        local line = line_at(s, pos)
        if is_feedback(line) then
            break
        end
        -- A blank line ends the table, except in a one-column result, where it can be a NULL.
        if line == "" and (#header > 1 or (feedback_after(s, pos))) then
            break
        end
        local record, next_pos = parse_record(s, pos)
        if not record or #record ~= #header then
            break
        end
        rows[#rows + 1] = record
        pos = next_pos
    end
    local _, rest = feedback_after(s, pos)
    local names = vim.tbl_map(function(c)
        return c.text
    end, header)
    return { kind = "table", names = names, rows = rows, null = opts.null }, rest
end

---Parse a fixed-width table (DESC output) from its header and dashed line.
local function parse_fixed_table(s, pos)
    local head, dash_pos = line_at(s, pos)
    if not head:match("%S") or dash_pos > #s then
        return nil
    end
    local dashes, row_pos = line_at(s, dash_pos)
    if not dashes:match("^[%s%-]+$") or not dashes:find("--", 1, true) then
        return nil
    end
    local spans = {}
    for from, to in dashes:gmatch("()%-+()") do
        spans[#spans + 1] = { from, to - 1 }
    end
    spans[#spans][2] = math.huge
    local function cut(line)
        local ascii = not line:find("[\128-\255]")
        return vim.tbl_map(function(span)
            local last = math.min(span[2], #line)
            local text = ascii and line:sub(span[1], last)
                or vim.fn.strcharpart(line, span[1] - 1, last - span[1] + 1)
            return { text = vim.trim(text), quoted = false }
        end, spans)
    end
    local names = vim.tbl_map(function(c)
        return c.text
    end, cut(head))
    local rows = {}
    pos = row_pos
    while pos <= #s do
        local line, after = line_at(s, pos)
        if not line:match("%S") or is_feedback(line) then
            break
        end
        rows[#rows + 1] = cut(line)
        pos = after
    end
    local _, rest = feedback_after(s, pos)
    return { kind = "table", names = names, rows = rows, null = "" }, rest
end

---Split sqlplus output into tables and plain text blocks.
---@param raw string
---@return table[]
function M.parse(raw)
    local s = (raw or ""):gsub("\r\n", "\n")
    local blocks, text, pos = {}, {}, 1
    local function flush()
        while text[1] == "" do
            table.remove(text, 1)
        end
        while text[#text] == "" do
            table.remove(text)
        end
        if #text > 0 then
            blocks[#blocks + 1] = { kind = "text", lines = text }
        end
        text = {}
    end
    while pos <= #s do
        local tbl, after
        if s:sub(pos, pos) == '"' then
            tbl, after = parse_csv_table(s, pos)
        else
            tbl, after = parse_fixed_table(s, pos)
        end
        if tbl then
            flush()
            blocks[#blocks + 1] = tbl
            pos = after
        else
            local line
            line, pos = line_at(s, pos)
            text[#text + 1] = (line:gsub("%s+$", ""))
        end
    end
    flush()
    for _, block in ipairs(blocks) do
        if block.kind == "table" then
            block.order, block.wide, block.numeric = {}, {}, {}
            for i = 1, #block.rows do
                block.order[i] = i
            end
            for c = 1, #block.names do
                local seen, numeric = false, true
                for _, row in ipairs(block.rows) do
                    local cell = row[c]
                    if cell.text ~= "" then
                        seen = true
                        if cell.quoted or not tonumber(cell.text) then
                            numeric = false
                            break
                        end
                    end
                end
                block.numeric[c] = seen and numeric
            end
        end
    end
    return blocks
end

-- -------------------------------------------------------------- rendering

local width_of = api.nvim_strwidth

local function clip(text, max)
    text = text:gsub("\n", "↵"):gsub("%c", " ")
    if width_of(text) <= max then
        return text
    end
    local n = max - 1
    local out = vim.fn.strcharpart(text, 0, n)
    while width_of(out) > max - 1 do
        n = n - 1
        out = vim.fn.strcharpart(text, 0, n)
    end
    return out .. "…"
end

local function render_table(tbl, lines, marks)
    local ncols, shown = #tbl.names, math.min(#tbl.rows, opts.max_rows)
    local widths, heads, cells = {}, {}, {}
    for c = 1, ncols do
        local max = tbl.wide[c] and math.huge or opts.max_col_width
        heads[c] = clip(tbl.names[c], max)
        if tbl.sort and tbl.sort.col == c then
            heads[c] = heads[c] .. (tbl.sort.desc and " ▼" or " ▲")
        end
        widths[c] = width_of(heads[c])
    end
    for r = 1, shown do
        local row, out = tbl.rows[tbl.order[r]], {}
        for c = 1, ncols do
            local text = row[c].text
            out[c] = text == "" and tbl.null or clip(text, tbl.wide[c] and math.huge or opts.max_col_width)
            widths[c] = math.max(widths[c], width_of(out[c]))
        end
        cells[r] = out
    end

    -- Screen column where each cell starts, used by the cell motions.
    tbl.starts, tbl.widths = {}, widths
    local at = 1
    for c = 1, ncols do
        tbl.starts[c] = at
        at = at + widths[c] + width_of(SEP)
    end

    local function add(values, row)
        local lnum, parts, col = #lines, { " " }, 1
        for c = 1, ncols do
            local fill = string.rep(" ", widths[c] - width_of(values[c]))
            local text = tbl.numeric[c] and fill .. values[c] or values[c] .. fill
            if row and row[c].text == "" then
                marks[#marks + 1] = { lnum, col, col + #text, "OravimGridNull" }
            elseif row and tbl.numeric[c] then
                marks[#marks + 1] = { lnum, col, col + #text, "OravimGridNumber" }
            end
            parts[#parts + 1] = text
            col = col + #text
            if c < ncols then
                parts[#parts + 1] = SEP
                marks[#marks + 1] = { lnum, col, col + #SEP, "OravimGridBorder" }
                col = col + #SEP
            end
        end
        lines[#lines + 1] = table.concat(parts)
        if not row then
            marks[#marks + 1] = { lnum, 0, #lines[#lines], "OravimGridHeader" }
        end
    end

    tbl.header_line = #lines + 1
    add(heads)
    local rule = {}
    for c = 1, ncols do
        rule[c] = string.rep("─", widths[c])
    end
    lines[#lines + 1] = "─" .. table.concat(rule, "─┼─")
    marks[#marks + 1] = { #lines - 1, 0, #lines[#lines], "OravimGridBorder" }
    tbl.first_line = #lines + 1
    for r = 1, shown do
        add(cells[r], tbl.rows[tbl.order[r]])
    end
    tbl.last_line = #lines
    local footer = string.format(" %d row%s", #tbl.rows, #tbl.rows == 1 and "" or "s")
    if shown < #tbl.rows then
        footer = string.format(" showing %d of %d rows (results.grid.max_rows)", shown, #tbl.rows)
    end
    lines[#lines + 1] = footer
    marks[#marks + 1] = { #lines - 1, 0, #footer, "OravimGridFooter" }
end

local function draw(buf)
    local state = states[buf]
    local lines, marks = {}, {}
    for i, block in ipairs(state.blocks) do
        if i > 1 then
            lines[#lines + 1] = ""
        end
        if block.kind == "table" then
            render_table(block, lines, marks)
        else
            for _, line in ipairs(block.lines) do
                if line:match("^%u%u%u?%d?%-%d+") or line:match("^ERROR") then
                    marks[#marks + 1] = { #lines, 0, #line, "OravimGridError" }
                end
                lines[#lines + 1] = line
            end
        end
    end
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, m in ipairs(marks) do
        api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end
    return #lines
end

---Cut a string to the visible part of a horizontally scrolled window.
local function visible_part(text, leftcol, width)
    local out, col = {}, 0
    for _, ch in ipairs(vim.fn.split(text, "\\zs")) do
        if col >= leftcol + width then
            break
        end
        if col >= leftcol then
            out[#out + 1] = ch
        end
        col = col + width_of(ch)
    end
    return table.concat(out)
end

local function set_local(win, name, value)
    api.nvim_set_option_value(name, value, { win = win, scope = "local" })
end

---Winbar: run summary at the top, column names once the header scrolls away.
local function update_winbar(win)
    local buf = api.nvim_win_get_buf(win)
    local state = states[buf]
    if not state then
        return
    end
    local view = api.nvim_win_call(win, vim.fn.winsaveview)
    local bar = state.summary
    for _, tbl in ipairs(state.blocks) do
        if tbl.kind == "table" and view.topline > tbl.header_line and view.topline <= tbl.last_line then
            local header = api.nvim_buf_get_lines(buf, tbl.header_line - 1, tbl.header_line, false)[1]
            local text = visible_part(header, view.leftcol, api.nvim_win_get_width(win))
            bar = "%#OravimGridHeader#" .. text:gsub("%%", "%%%%")
        end
    end
    if vim.wo[win].winbar ~= bar then
        set_local(win, "winbar", bar)
    end
end

-- ------------------------------------------------------------ navigation

---Table, displayed row and column under the cursor.
local function locate()
    local state = states[api.nvim_get_current_buf()]
    if not state then
        return
    end
    local lnum, vcol = vim.fn.line("."), vim.fn.virtcol(".") - 1
    for _, tbl in ipairs(state.blocks) do
        if tbl.kind == "table" and lnum >= tbl.header_line and lnum <= tbl.last_line then
            local col = 1
            for c, start in ipairs(tbl.starts) do
                if vcol >= start - 1 then
                    col = c
                end
            end
            local r = lnum - tbl.first_line + 1
            return tbl, r >= 1 and r or nil, col
        end
    end
end

local function goto_cell(tbl, lnum, c)
    local vcol = tbl.starts[c] + 1
    api.nvim_win_set_cursor(0, { lnum, math.max(vim.fn.virtcol2col(0, lnum, vcol) - 1, 0) })
    local view, width = vim.fn.winsaveview(), api.nvim_win_get_width(0)
    if tbl.starts[c] + tbl.widths[c] > view.leftcol + width then
        view.leftcol = math.min(tbl.starts[c] + tbl.widths[c] - width + 1, tbl.starts[c] - 1)
        vim.fn.winrestview(view)
    elseif tbl.starts[c] <= view.leftcol then
        view.leftcol = tbl.starts[c] - 1
        vim.fn.winrestview(view)
    end
end

local function move_column(step)
    local tbl, _, c = locate()
    if tbl then
        local target = c + step * vim.v.count1
        goto_cell(tbl, vim.fn.line("."), math.max(1, math.min(#tbl.names, target)))
    else
        vim.cmd("normal! " .. vim.v.count1 .. (step > 0 and "w" or "b"))
    end
end

local function move_table(step)
    local lnum, target = vim.fn.line("."), nil
    local state = states[api.nvim_get_current_buf()]
    for _, tbl in ipairs(state and state.blocks or {}) do
        if tbl.kind == "table" then
            local first = math.min(tbl.first_line, tbl.last_line)
            if step > 0 and first > lnum and not target then
                target = tbl
            elseif step < 0 and tbl.last_line < lnum then
                target = tbl
            end
        end
    end
    if target then
        goto_cell(target, math.min(target.first_line, target.last_line), 1)
    end
end

local function redraw_at(tbl, c, lnum)
    draw(api.nvim_get_current_buf())
    goto_cell(tbl, math.min(lnum, tbl.last_line), c)
    update_winbar(api.nvim_get_current_win())
end

local function toggle_width()
    local tbl, _, c = locate()
    if tbl then
        tbl.wide[c] = not tbl.wide[c]
        redraw_at(tbl, c, vim.fn.line("."))
    end
end

---Cycle ascending, descending, original order. NULLs stay last.
local function toggle_sort()
    local tbl, _, c = locate()
    if not tbl then
        return
    end
    local cur = tbl.sort
    if not cur or cur.col ~= c then
        tbl.sort = { col = c, desc = false }
    elseif not cur.desc then
        tbl.sort = { col = c, desc = true }
    else
        tbl.sort = nil
    end
    for i = 1, #tbl.rows do
        tbl.order[i] = i
    end
    if tbl.sort then
        local keys, desc = {}, tbl.sort.desc
        for i, row in ipairs(tbl.rows) do
            local text = row[c].text
            if text ~= "" then
                keys[i] = tbl.numeric[c] and tonumber(text) or text
            end
        end
        table.sort(tbl.order, function(a, b)
            local x, y = keys[a], keys[b]
            if x == y then
                return a < b
            elseif x == nil or y == nil then
                return y == nil
            elseif desc then
                return x > y
            end
            return x < y
        end)
    end
    redraw_at(tbl, c, vim.fn.line("."))
end

local function yank(text, what)
    vim.fn.setreg(vim.v.register, text)
    vim.notify("Yanked " .. what, vim.log.levels.INFO, { title = "oravim" })
end

local function row_tsv(row)
    return table.concat(vim.tbl_map(function(cell)
        return (cell.text:gsub("[\t\n]", " "))
    end, row), "\t")
end

local function yank_cell()
    local tbl, r, c = locate()
    if tbl then
        yank(r and tbl.rows[tbl.order[r]][c].text or tbl.names[c], tbl.names[c])
    end
end

local function yank_row()
    local tbl, r = locate()
    if tbl and r then
        yank(row_tsv(tbl.rows[tbl.order[r]]), "row " .. r)
    end
end

local function yank_table()
    local tbl = locate()
    if tbl then
        local out = { table.concat(tbl.names, "\t") }
        for _, i in ipairs(tbl.order) do
            out[#out + 1] = row_tsv(tbl.rows[i])
        end
        yank(table.concat(out, "\n") .. "\n", #tbl.rows .. " rows")
    end
end

local function float_dimensions(lines, title)
    local width = width_of(title) + 4
    for _, line in ipairs(lines) do
        width = math.max(width, width_of(line) + 1)
    end
    width = math.max(math.min(width, math.floor(vim.o.columns * 0.8)), 1)
    local height = 0
    for _, line in ipairs(lines) do
        height = height + math.max(1, math.ceil(width_of(line) / width))
    end
    height = math.max(1, math.min(height, math.floor(vim.o.lines * 0.7)))
    return width, height
end

---Open a small float over the editor; q or <Esc> closes it.
local function open_float(lines, title)
    local width, height = float_dimensions(lines, title)
    local buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].modifiable = false
    local win = api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((vim.o.lines - height) / 2) - 1,
        col = math.floor((vim.o.columns - width) / 2),
        style = "minimal",
        border = "rounded",
        title = " " .. title .. " ",
    })
    set_local(win, "wrap", true)
    set_local(win, "winbar", "")
    for _, lhs in ipairs({ "q", "<Esc>" }) do
        vim.keymap.set("n", lhs, "<cmd>close<cr>", { buffer = buf, nowait = true })
    end
    return buf, win
end

---Update an existing float's lines, highlights, and dimensions in-place.
local function update_float(buf, win, lines, marks, title)
    if not (api.nvim_buf_is_valid(buf) and api.nvim_win_is_valid(win)) then
        return
    end
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, m in ipairs(marks or {}) do
        api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end
    local width, height = float_dimensions(lines, title)
    api.nvim_win_set_config(win, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((vim.o.lines - height) / 2) - 1,
        col = math.floor((vim.o.columns - width) / 2),
    })
end

local function cache_key(conn, owner, table_name)
    return (conn.conn_string or conn.name or "") .. "|" .. owner .. "." .. table_name
end

---Collect cached column metadata matching col_name across referenced tables.
local function lookup_col_meta(conn, tables, col_name)
    local matches, missing_by_owner = {}, {}
    local target = col_name:upper()
    for _, ref in ipairs(tables or {}) do
        local key = cache_key(conn, ref.owner, ref.table)
        local entry = col_cache[key]
        if entry == nil then
            missing_by_owner[ref.owner] = missing_by_owner[ref.owner] or {}
            table.insert(missing_by_owner[ref.owner], ref.table)
        elseif entry[target] then
            matches[#matches + 1] = entry[target]
        end
    end
    return matches, missing_by_owner
end

---Build lines and highlight marks for the K cell/column inspection float.
local function build_cell_float(matches, loading, cell_lines)
    local lines, marks = {}, {}
    if loading then
        lines[#lines + 1] = "Loading column info..."
        marks[#marks + 1] = { 0, 0, #lines[1], "OravimGridFooter" }
    else
        for _, info in ipairs(matches) do
            local null_tag = info.nullable and "NULL" or "NOT NULL"
            local header = string.format("%s.%s  %s  %s", info.table, info.column, info.type, null_tag)
            lines[#lines + 1] = header
            marks[#marks + 1] = { #lines - 1, 0, #header, "OravimGridHeader" }
            if info.comment and info.comment ~= "" then
                for _, cline in ipairs(vim.split(info.comment, "\n", { plain = true })) do
                    lines[#lines + 1] = cline
                    marks[#marks + 1] = { #lines - 1, 0, #cline, "OravimGridFooter" }
                end
            end
        end
    end
    if cell_lines then
        if #lines > 0 then
            local rule = string.rep("─", 32)
            lines[#lines + 1] = rule
            marks[#marks + 1] = { #lines - 1, 0, #rule, "OravimGridBorder" }
        end
        for _, line in ipairs(cell_lines) do
            lines[#lines + 1] = line
        end
    elseif #lines == 0 then
        lines[#lines + 1] = "(no column metadata found)"
        marks[#marks + 1] = { 0, 0, #lines[1], "OravimGridFooter" }
    end
    return lines, marks
end

local function show_cell()
    local state = states[api.nvim_get_current_buf()]
    local tbl, r, c = locate()
    if not tbl then
        return
    end
    local col_name = tbl.names[c]
    local cell_lines
    if r then
        local text = tbl.rows[tbl.order[r]][c].text
        cell_lines = vim.split(text == "" and opts.null or text, "\n", { plain = true })
    end

    local conn = state and state.conn
    local tables = state and state.tables or {}
    local matches, missing_by_owner = {}, {}
    if conn and #tables > 0 then
        matches, missing_by_owner = lookup_col_meta(conn, tables, col_name)
    end
    local has_missing = next(missing_by_owner) ~= nil

    local lines, marks = build_cell_float(matches, has_missing, cell_lines)
    local buf, win = open_float(lines, col_name)
    for _, m in ipairs(marks) do
        api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end

    if not has_missing then
        return
    end

    local schema = require("oravim.schema")
    local pending = 0
    for _ in pairs(missing_by_owner) do
        pending = pending + 1
    end
    for owner, tbl_list in pairs(missing_by_owner) do
        schema.list_column_details(conn, owner, tbl_list, function(by_table)
            if by_table then
                for _, tname in ipairs(tbl_list) do
                    local upper = tname:upper()
                    col_cache[cache_key(conn, owner, upper)] = by_table[upper] or {}
                end
            end
            pending = pending - 1
            if pending == 0 then
                local updated_matches = lookup_col_meta(conn, tables, col_name)
                local updated_lines, updated_marks = build_cell_float(updated_matches, false, cell_lines)
                update_float(buf, win, updated_lines, updated_marks, col_name)
            end
        end)
    end
end

---Show one row vertically, one line per column with full values.
local function show_record(tbl, r)
    local row, label = tbl.rows[tbl.order[r]], 0
    for _, name in ipairs(tbl.names) do
        label = math.max(label, width_of(name))
    end
    local lines, marks = {}, {}
    for c, name in ipairs(tbl.names) do
        local text = row[c].text
        local pad = string.rep(" ", label - width_of(name))
        for i, part in ipairs(vim.split(text == "" and opts.null or text, "\n")) do
            local left = i == 1 and " " .. name .. pad or string.rep(" ", label + 1)
            lines[#lines + 1] = left .. SEP .. part
            marks[#marks + 1] = { #lines - 1, 0, #left, "OravimGridHeader" }
            marks[#marks + 1] = { #lines - 1, #left, #left + #SEP, "OravimGridBorder" }
            if text == "" then
                marks[#marks + 1] = { #lines - 1, #left + #SEP, #lines[#lines], "OravimGridNull" }
            end
        end
    end
    local buf, win = open_float(lines, string.format("row %d/%d", r, #tbl.rows))
    for _, m in ipairs(marks) do
        api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
    end
    local function step(n)
        return function()
            local target = r + n * vim.v.count1
            if tbl.rows[target] then
                api.nvim_win_close(win, true)
                show_record(tbl, target)
            end
        end
    end
    vim.keymap.set("n", "]r", step(1), { buffer = buf })
    vim.keymap.set("n", "[r", step(-1), { buffer = buf })
end

local keys = {
    { "w", function() move_column(1) end, "Next column" },
    { "b", function() move_column(-1) end, "Previous column" },
    { "]]", function() move_table(1) end, "Next result" },
    { "[[", function() move_table(-1) end, "Previous result" },
    { "<CR>", function()
        local tbl, r = locate()
        if tbl and r then
            show_record(tbl, r)
        end
    end, "Show row vertically (]r / [r to step)" },
    { "K", show_cell, "Show column info & full cell" },
    { "gs", toggle_sort, "Sort by column" },
    { "za", toggle_width, "Expand / shrink column" },
    { "yc", yank_cell, "Yank cell" },
    { "yr", yank_row, "Yank row (TSV)" },
    { "yA", yank_table, "Yank whole result (TSV)" },
    { "q", "<cmd>close<cr>", "Close results" },
}

local function show_help()
    local lines = {}
    for _, k in ipairs(keys) do
        lines[#lines + 1] = string.format(" %-5s %s", k[1], k[3])
    end
    open_float(lines, "Oravim results")
end

-- ------------------------------------------------------------ entry points

local function summarize(blocks, res)
    local message, tables, rows = nil, 0, 0
    for _, block in ipairs(blocks) do
        if block.kind == "table" then
            tables, rows = tables + 1, rows + #block.rows
        else
            for _, line in ipairs(block.lines) do
                message = message or line:match("^%u%u%u?%d?%-%d+.*")
            end
        end
    end
    local time = res.duration and string.format("  %.3fs", res.duration) or ""
    if message or not res.ok then
        local text = (message or "failed"):gsub("%%", "%%%%")
        return "%#OravimGridError# ✗ " .. text .. time
    end
    local what = "done"
    if tables > 0 then
        what = string.format("%d row%s", rows, rows == 1 and "" or "s")
        if tables > 1 then
            what = tables .. " results, " .. what
        end
    end
    return "%#OravimGridOk# ✓ " .. what .. "%#OravimGridFooter#" .. time .. "%=g? help "
end

---@param buf integer
---@return boolean
function M.active(buf)
    return states[buf] ~= nil
end

---Forget grid state, e.g. while the loader is drawn in the same buffer.
---@param buf integer
function M.clear(buf)
    states[buf] = nil
    if api.nvim_buf_is_valid(buf) then
        api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            set_local(win, "winbar", "")
        end
    end
end

---@param buf integer
local function attach(buf)
    if vim.b[buf].oravim_grid then
        return
    end
    vim.b[buf].oravim_grid = true
    for _, k in ipairs(keys) do
        vim.keymap.set("n", k[1], k[2], { buffer = buf, silent = true, nowait = true, desc = k[3] })
    end
    vim.keymap.set("n", "g?", show_help, { buffer = buf, desc = "Results help" })
    api.nvim_create_autocmd("BufWipeout", {
        group = group,
        buffer = buf,
        callback = function()
            states[buf] = nil
        end,
    })
end

api.nvim_create_autocmd({ "WinScrolled", "WinResized" }, {
    group = group,
    callback = function()
        for buf in pairs(states) do
            for _, win in ipairs(vim.fn.win_findbuf(buf)) do
                update_winbar(win)
            end
        end
    end,
})

---Render a result into buf, which is shown in win.
---@param buf integer
---@param win integer
---@param res { ok: boolean, stdout: string, stderr: string, duration?: number, sql?: string, conn?: table, schema_owner?: string }
function M.show(buf, win, res)
    local body = res.stdout
    if not res.ok and res.stderr ~= "" then
        body = res.stderr
    end
    local blocks = M.parse(body)
    if #blocks == 0 then
        blocks = { { kind = "text", lines = { "(no output)" } } }
    end
    states[buf] = {
        blocks = blocks,
        summary = summarize(blocks, res),
        conn = res.conn,
        tables = M.extract_tables(res.sql, res.schema_owner),
    }
    attach(buf)
    local count = draw(buf)

    for name, value in pairs({
        wrap = false, list = false, spell = false, cursorline = true, number = false,
        relativenumber = false, signcolumn = "no", foldcolumn = "0", statuscolumn = "", sidescrolloff = 0,
    }) do
        set_local(win, name, value)
    end
    if opts.auto_height and vim.fn.winnr("$") > 1 then
        local max = math.floor(vim.o.lines * opts.auto_height)
        api.nvim_win_set_height(win, math.max(4, math.min(count + 1, max)))
    end
    local first = blocks[1]
    local lnum = first.kind == "table" and math.min(first.first_line, first.last_line) or 1
    api.nvim_win_call(win, function()
        vim.fn.winrestview({ topline = 1, leftcol = 0, lnum = lnum, col = 1 })
    end)
    update_winbar(win)
end

return M
