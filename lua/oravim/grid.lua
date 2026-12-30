local M = {}
local api, fn = vim.api, vim.fn
local width_of = api.nvim_strwidth
local ns = api.nvim_create_namespace("oravim_grid")
local group = api.nvim_create_augroup("oravim_grid", { clear = true })
local SEP = " │ "

local opts = { null = "∅", max_col_width = 40, max_rows = 1000, auto_height = 0.45 }
local states, col_cache, stop_kw = {}, {}, {}
for w in
  ("WHERE GROUP ORDER HAVING UNION MINUS INTERSECT JOIN LEFT RIGHT INNER FULL CROSS CONNECT START FETCH OFFSET ON SET VALUES"):gmatch(
    "%S+"
  )
do
  stop_kw[w] = true
end

function M.extract_tables(sql, default_owner)
  if not sql or sql == "" then return {} end
  local upper = sql:gsub("/%*.-%*/", " "):gsub("%-%-[^\n]*", " "):gsub("''", " "):gsub("'[^']*'", " "):upper()
  local refs, seen = {}, {}
  local function add(tok)
    if not tok or tok == "" then return end
    local ro, rt = tok:match("^([^%.]+)%.([^%.]+)$")
    local tbl = (rt or tok):gsub('"', "")
    local owner = (ro and ro ~= "" and ro:gsub('"', "")) or (default_owner and default_owner:upper()) or ""
    if tbl == "" or tbl == "DUAL" or tbl == "SELECT" or stop_kw[tbl] or owner == "" or seen[owner .. "." .. tbl] then
      return
    end
    seen[owner .. "." .. tbl], refs[#refs + 1] = true, { owner = owner, table = tbl }
  end
  for tok in upper:gmatch('%f[%w_]JOIN%s+([%w_#$%.%"]+)') do
    add(tok)
  end
  for list in upper:gmatch("%f[%w_]FROM%s+([^;%(%)]+)") do
    local cut = #list
    for pos, w in list:gmatch("()([%a_][%w_$#]*)") do
      if stop_kw[w] then
        cut = pos - 1
        break
      end
    end
    for chunk in list:sub(1, cut):gmatch("[^,]+") do
      add(chunk:match('^%s*([%w_#$%.%"]+)'))
    end
  end
  return refs
end

local function set_highlights()
  for name, link in
    ("Header:Title Border:NonText Null:Comment Number:Number Footer:Comment Ok:DiagnosticOk Error:DiagnosticError"):gmatch(
      "(%a+):(%a+)"
    )
  do
    api.nvim_set_hl(0, "OravimGrid" .. name, { link = link, default = true })
  end
end

function M.setup(user)
  opts = vim.tbl_extend("force", opts, user or {})
  set_highlights()
  api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
end

-- parsing

local function line_at(s, pos)
  local stop = s:find("\n", pos, true) or #s + 1
  return s:sub(pos, stop - 1), stop + 1
end

local function is_feedback(line)
  return line:match("^%s*%d+ rows? selected%.%s*$") ~= nil or line:match("^%s*no rows selected%s*$") ~= nil
end

local function feedback_after(s, pos)
  while pos <= #s do
    local line, after = line_at(s, pos)
    if is_feedback(line) then return true, after end
    if line:match("%S") then return false, pos end
    pos = after
  end
  return true, pos
end

local function make_table(header, rows, null)
  local names, order, numeric = {}, {}, {}
  for i, c in ipairs(header) do
    names[i] = c.text
  end
  for i = 1, #rows do
    order[i] = i
  end
  for c = 1, #names do
    local seen, num = false, true
    for _, row in ipairs(rows) do
      if row[c].text ~= "" then
        seen = true
        if row[c].quoted or not tonumber(row[c].text) then
          num = false
          break
        end
      end
    end
    numeric[c] = seen and num
  end
  return { kind = "table", names = names, rows = rows, null = null, order = order, wide = {}, numeric = numeric }
end

local function parse_record(s, pos)
  local rec, len = {}, #s
  while true do
    if s:sub(pos, pos) == '"' then
      local parts, from = {}, pos + 1
      while true do
        local q = s:find('"', from, true)
        if not q then return nil, pos end
        parts[#parts + 1] = s:sub(from, q - 1)
        if s:sub(q + 1, q + 1) ~= '"' then
          pos = q + 1
          break
        end
        parts[#parts + 1], from = '"', q + 2
      end
      rec[#rec + 1] = { text = table.concat(parts), quoted = true }
    else
      local stop = s:find("[,\n]", pos) or len + 1
      rec[#rec + 1], pos = { text = vim.trim(s:sub(pos, stop - 1)), quoted = false }, stop
    end
    local ch = s:sub(pos, pos)
    if ch == "," then
      pos = pos + 1
    elseif ch == "\n" or ch == "" then
      return rec, pos + 1
    else
      return nil, pos
    end
  end
end

local function parse_table(s, pos)
  if s:sub(pos, pos) == '"' then
    local header, after = parse_record(s, pos)
    if not header then return nil end
    for _, c in ipairs(header) do
      if not c.quoted then return nil end
    end
    local rows = {}
    pos = after
    while pos <= #s do
      local line = line_at(s, pos)
      if is_feedback(line) or (line == "" and (#header > 1 or feedback_after(s, pos))) then break end
      local rec, next_pos = parse_record(s, pos)
      if not rec or #rec ~= #header then break end
      rows[#rows + 1], pos = rec, next_pos
    end
    local _, rest = feedback_after(s, pos)
    return make_table(header, rows, opts.null), rest
  end
  local head, dash_pos = line_at(s, pos)
  if not head:match("%S") or dash_pos > #s then return nil end
  local dashes, row_pos = line_at(s, dash_pos)
  if not dashes:match("^[%s%-]+$") or not dashes:find("--", 1, true) then return nil end
  local spans = {}
  for from, to in dashes:gmatch("()%-+()") do
    spans[#spans + 1] = { from, to - 1 }
  end
  spans[#spans][2] = math.huge
  local function cut(line)
    local row = {}
    for i, sp in ipairs(spans) do
      row[i] = { text = vim.trim(fn.strcharpart(line, sp[1] - 1, math.min(sp[2], #line) - sp[1] + 1)), quoted = false }
    end
    return row
  end
  local rows = {}
  pos = row_pos
  while pos <= #s do
    local line, after = line_at(s, pos)
    if not line:match("%S") or is_feedback(line) then break end
    rows[#rows + 1], pos = cut(line), after
  end
  local _, rest = feedback_after(s, pos)
  return make_table(cut(head), rows, ""), rest
end

function M.parse(raw)
  local s, blocks, text, pos = (raw or ""):gsub("\r\n", "\n"), {}, {}, 1
  local function flush()
    while text[1] == "" do
      table.remove(text, 1)
    end
    while text[#text] == "" do
      table.remove(text)
    end
    if #text > 0 then
      blocks[#blocks + 1], text = { kind = "text", lines = text }, {}
    end
  end
  while pos <= #s do
    local tbl, after = parse_table(s, pos)
    if tbl then
      flush()
      blocks[#blocks + 1], pos = tbl, after
    else
      local line
      line, pos = line_at(s, pos)
      text[#text + 1] = (line:gsub("%s+$", ""))
    end
  end
  flush()
  return blocks
end

-- rendering

local function set_buf_lines(buf, lines, marks)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, m in ipairs(marks or {}) do
    api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

local function clip(text, max)
  text = text:gsub("\n", "↵"):gsub("%c", " ")
  if width_of(text) <= max then return text end
  local n, out = max - 1, fn.strcharpart(text, 0, max - 1)
  while width_of(out) > max - 1 do
    n = n - 1
    out = fn.strcharpart(text, 0, n)
  end
  return out .. "…"
end

local function render_table(tbl, lines, marks)
  local ncols = #tbl.names
  local shown = tbl.all_rows and #tbl.rows or math.min(#tbl.rows, opts.max_rows)
  local widths, heads, cells = {}, {}, {}
  for c = 1, ncols do
    local max = tbl.wide[c] and math.huge or opts.max_col_width
    local h = clip(tbl.names[c], max)
    heads[c] = (tbl.sort and tbl.sort.col == c) and (h .. (tbl.sort.desc and " ▼" or " ▲")) or h
    widths[c] = width_of(heads[c])
    for r = 1, shown do
      cells[r] = cells[r] or {}
      local t = tbl.rows[tbl.order[r]][c].text
      cells[r][c] = t == "" and tbl.null or clip(t, max)
      widths[c] = math.max(widths[c], width_of(cells[r][c]))
    end
  end

  tbl.starts, tbl.widths = {}, widths
  local at, rule = 1, {}
  for c = 1, ncols do
    tbl.starts[c], at, rule[c] = at, at + widths[c] + width_of(SEP), string.rep("─", widths[c])
  end

  local function add(values, row)
    local lnum, parts, col = #lines, { " " }, 1
    for c = 1, ncols do
      local fill = string.rep(" ", widths[c] - width_of(values[c]))
      local text = tbl.numeric[c] and fill .. values[c] or values[c] .. fill
      if row and (row[c].text == "" or tbl.numeric[c]) then
        marks[#marks + 1] = { lnum, col, col + #text, row[c].text == "" and "OravimGridNull" or "OravimGridNumber" }
      end
      parts[#parts + 1], col = text, col + #text
      if c < ncols then
        parts[#parts + 1], marks[#marks + 1], col = SEP, { lnum, col, col + #SEP, "OravimGridBorder" }, col + #SEP
      end
    end
    lines[#lines + 1] = table.concat(parts)
    if not row then marks[#marks + 1] = { lnum, 0, #lines[#lines], "OravimGridHeader" } end
  end

  tbl.header_line = #lines + 1
  add(heads)
  lines[#lines + 1], marks[#marks + 1] = "─" .. table.concat(rule, "─┼─"), { #lines, 0, 0, "OravimGridBorder" }
  marks[#marks][3] = #lines[#lines]
  tbl.first_line = #lines + 1
  for r = 1, shown do
    add(cells[r], tbl.rows[tbl.order[r]])
  end
  tbl.last_line = #lines
  local footer = shown < #tbl.rows and string.format(" showing %d of %d rows (zA to show all)", shown, #tbl.rows)
    or string.format(" %d row%s", #tbl.rows, #tbl.rows == 1 and "" or "s")
  lines[#lines + 1], marks[#marks + 1] = footer, { #lines, 0, #footer, "OravimGridFooter" }
end

local function draw(buf)
  local lines, marks = {}, {}
  for i, b in ipairs(states[buf].blocks) do
    if i > 1 then lines[#lines + 1] = "" end
    if b.kind == "table" then
      render_table(b, lines, marks)
    else
      for _, l in ipairs(b.lines) do
        if l:match("^%u%u%u?%d?%-%d+") or l:match("^ERROR") then
          marks[#marks + 1] = { #lines, 0, #l, "OravimGridError" }
        end
        lines[#lines + 1] = l
      end
    end
  end
  set_buf_lines(buf, lines, marks)
  return #lines
end

local function update_winbar(win)
  local buf = api.nvim_win_get_buf(win)
  local st = states[buf]
  if not st then return end
  local view, bar = api.nvim_win_call(win, fn.winsaveview), st.summary
  for _, tbl in ipairs(st.blocks) do
    if tbl.kind == "table" and view.topline > tbl.header_line and view.topline <= tbl.last_line then
      local hdr = api.nvim_buf_get_lines(buf, tbl.header_line - 1, tbl.header_line, false)[1]
      local out, col, w = {}, 0, api.nvim_win_get_width(win)
      for _, ch in ipairs(fn.split(hdr, "\\zs")) do
        if col >= view.leftcol + w then break end
        if col >= view.leftcol then out[#out + 1] = ch end
        col = col + width_of(ch)
      end
      bar = "%#OravimGridHeader#" .. table.concat(out):gsub("%%", "%%%%")
    end
  end
  if vim.wo[win].winbar ~= bar then api.nvim_set_option_value("winbar", bar, { win = win, scope = "local" }) end
end

-- navigation & actions

local function locate()
  local st = states[api.nvim_get_current_buf()]
  local lnum, vcol = fn.line("."), fn.virtcol(".") - 1
  for _, tbl in ipairs(st and st.blocks or {}) do
    if tbl.kind == "table" and lnum >= tbl.header_line and lnum <= tbl.last_line then
      local col = 1
      for c, start in ipairs(tbl.starts) do
        if vcol >= start - 1 then col = c end
      end
      local r = lnum - tbl.first_line + 1
      return tbl, r >= 1 and r or nil, col
    end
  end
end

local function goto_cell(tbl, lnum, c)
  api.nvim_win_set_cursor(0, { lnum, math.max(fn.virtcol2col(0, lnum, tbl.starts[c] + 1) - 1, 0) })
  local view, w, left = fn.winsaveview(), api.nvim_win_get_width(0), tbl.starts[c]
  if left + tbl.widths[c] > view.leftcol + w then
    view.leftcol = math.min(left + tbl.widths[c] - w + 1, left - 1)
    fn.winrestview(view)
  elseif left <= view.leftcol then
    view.leftcol = left - 1
    fn.winrestview(view)
  end
end

local function move_col(step)
  local tbl, _, c = locate()
  if tbl then
    goto_cell(tbl, fn.line("."), math.max(1, math.min(#tbl.names, c + step * vim.v.count1)))
  else
    vim.cmd("normal! " .. vim.v.count1 .. (step > 0 and "w" or "b"))
  end
end

local function move_tbl(step)
  local lnum, target, st = fn.line("."), nil, states[api.nvim_get_current_buf()]
  for _, tbl in ipairs(st and st.blocks or {}) do
    if tbl.kind == "table" then
      local first = math.min(tbl.first_line, tbl.last_line)
      if (step > 0 and first > lnum and not target) or (step < 0 and tbl.last_line < lnum) then target = tbl end
    end
  end
  if target then goto_cell(target, math.min(target.first_line, target.last_line), 1) end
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
    redraw_at(tbl, c, fn.line("."))
  end
end

local function toggle_all_rows()
  local tbl, _, c = locate()
  local lnum = fn.line(".")
  if not tbl then
    local st = states[api.nvim_get_current_buf()]
    for _, b in ipairs(st and st.blocks or {}) do
      if b.kind == "table" and lnum == b.last_line + 1 then
        tbl, c = b, 1
        break
      end
    end
  end
  if tbl and #tbl.rows > opts.max_rows then
    tbl.all_rows = not tbl.all_rows
    redraw_at(tbl, c, lnum)
  end
end

local function toggle_sort()
  local tbl, _, c = locate()
  if not tbl then return end
  local cur = tbl.sort
  tbl.sort = (not cur or cur.col ~= c) and { col = c, desc = false }
    or (not cur.desc and { col = c, desc = true } or nil)
  for i = 1, #tbl.rows do
    tbl.order[i] = i
  end
  if tbl.sort then
    local keys, desc = {}, tbl.sort.desc
    for i, row in ipairs(tbl.rows) do
      if row[c].text ~= "" then keys[i] = tbl.numeric[c] and tonumber(row[c].text) or row[c].text end
    end
    table.sort(tbl.order, function(a, b)
      local x, y = keys[a], keys[b]
      if x == y then return a < b end
      if x == nil or y == nil then return y == nil end
      return (desc and x > y) or (not desc and x < y)
    end)
  end
  redraw_at(tbl, c, fn.line("."))
end

local function row_tsv(row)
  local parts = {}
  for i, cell in ipairs(row) do
    parts[i] = (cell.text:gsub("[\t\n]", " "))
  end
  return table.concat(parts, "\t")
end

local function yank_kind(kind)
  local tbl, r, c = locate()
  if not tbl then return end
  local text, what
  if kind == "cell" then
    text, what = r and tbl.rows[tbl.order[r]][c].text or tbl.names[c], tbl.names[c]
  elseif kind == "row" and r then
    text, what = row_tsv(tbl.rows[tbl.order[r]]), "row " .. r
  elseif kind == "table" then
    local out = { table.concat(tbl.names, "\t") }
    for _, i in ipairs(tbl.order) do
      out[#out + 1] = row_tsv(tbl.rows[i])
    end
    text, what = table.concat(out, "\n") .. "\n", #tbl.rows .. " rows"
  end
  if text then
    fn.setreg(vim.v.register, text)
    vim.notify("Yanked " .. what, vim.log.levels.INFO, { title = "oravim" })
  end
end

local function float_cfg(lines, title, extra)
  local w, h = width_of(title) + 4, 0
  for _, l in ipairs(lines) do
    w = math.max(w, width_of(l) + 1)
  end
  w = math.max(math.min(w, math.floor(vim.o.columns * 0.8)), 1)
  for _, l in ipairs(lines) do
    h = h + math.max(1, math.ceil(width_of(l) / w))
  end
  h = math.max(1, math.min(h, math.floor(vim.o.lines * 0.7)))
  return vim.tbl_extend("force", {
    relative = "editor",
    width = w,
    height = h,
    row = math.floor((vim.o.lines - h) / 2) - 1,
    col = math.floor((vim.o.columns - w) / 2),
  }, extra or {})
end

local function open_float(lines, title, marks)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  set_buf_lines(buf, lines, marks)
  local cfg = float_cfg(lines, title, { style = "minimal", border = "rounded", title = " " .. title .. " " })
  local win = api.nvim_open_win(buf, true, cfg)
  vim.wo[win].wrap, vim.wo[win].winbar = true, ""
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true })
  vim.keymap.set("n", "<Esc>", "<cmd>close<cr>", { buffer = buf, nowait = true })
  return buf, win
end

local function show_cell()
  local st, tbl, r, c = states[api.nvim_get_current_buf()], locate()
  if not tbl then return end
  local col_name = tbl.names[c]
  local raw = r and tbl.rows[tbl.order[r]][c].text or nil
  local cell_lines = raw and vim.split(raw == "" and opts.null or raw, "\n", { plain = true }) or nil
  local conn, tables = st and st.conn, st and st.tables or {}
  local ckey = function(o, t)
    return (conn.conn_string or conn.name or "") .. "|" .. o .. "." .. t
  end

  local function build(loading)
    local matches, missing, lines, marks, target = {}, {}, {}, {}, col_name:upper()
    for _, ref in ipairs(conn and tables or {}) do
      local entry = col_cache[ckey(ref.owner, ref.table)]
      if entry == nil then
        missing[ref.owner] = missing[ref.owner] or {}
        table.insert(missing[ref.owner], ref.table)
      elseif entry[target] then
        matches[#matches + 1] = entry[target]
      end
    end
    if loading and next(missing) ~= nil then
      lines[1], marks[1] = "Loading column info...", { 0, 0, 22, "OravimGridFooter" }
    else
      for _, info in ipairs(matches) do
        local name = info.table .. "." .. info.column
        local ntag = info.nullable and "NULL" or "NOT NULL"
        local lnum = #lines
        lines[lnum + 1] = name .. "  " .. info.type .. "  " .. ntag
        marks[#marks + 1] = { lnum, 0, #name, "OravimGridHeader" }
        marks[#marks + 1] = { lnum, #name + 2, #name + 2 + #info.type, "OravimGridNumber" }
        marks[#marks + 1] = {
          lnum,
          #name + 4 + #info.type,
          #lines[lnum + 1],
          info.nullable and "OravimGridNull" or "OravimGridError",
        }
        for _, field in ipairs({
          { "Default:     ", info.default, "OravimGridNumber" },
          { "Constraints: ", info.constraints, "OravimGridOk" },
          { "Indexes:     ", info.indexes, nil },
        }) do
          if field[2] and field[2] ~= "" then
            local fl = #lines
            lines[fl + 1] = field[1] .. field[2]
            marks[#marks + 1] = { fl, 0, #field[1], "OravimGridFooter" }
            if field[3] then marks[#marks + 1] = { fl, #field[1], #lines[fl + 1], field[3] } end
          end
        end
        for _, cl in
          ipairs(info.comment and info.comment ~= "" and vim.split(info.comment, "\n", { plain = true }) or {})
        do
          lines[#lines + 1], marks[#marks + 1] = cl, { #lines, 0, #cl, "OravimGridFooter" }
        end
      end
    end
    if cell_lines then
      if #lines > 0 then
        lines[#lines + 1], marks[#marks + 1] = string.rep("─", 32), { #lines, 0, 96, "OravimGridBorder" }
      end
      if raw == "" then marks[#marks + 1] = { #lines, 0, #cell_lines[1], "OravimGridNull" } end
      vim.list_extend(lines, cell_lines)
    elseif #lines == 0 then
      lines[1], marks[1] = "(no column metadata found)", { 0, 0, 26, "OravimGridFooter" }
    end
    return lines, marks, missing
  end

  local lines, marks, missing = build(true)
  local buf, win = open_float(lines, col_name, marks)
  local pending = vim.tbl_count(missing)
  if pending == 0 then return end
  for owner, tbl_list in pairs(missing) do
    require("oravim.schema").list_column_details(conn, owner, tbl_list, function(by_table)
      if by_table then
        for _, tn in ipairs(tbl_list) do
          col_cache[ckey(owner, tn:upper())] = by_table[tn:upper()] or {}
        end
      end
      pending = pending - 1
      if pending == 0 and api.nvim_buf_is_valid(buf) and api.nvim_win_is_valid(win) then
        local ul, um = build(false)
        set_buf_lines(buf, ul, um)
        api.nvim_win_set_config(win, float_cfg(ul, col_name))
      end
    end)
  end
end

local function show_record(tbl, r)
  if not tbl then
    tbl, r = locate()
  end
  if not (tbl and r) then return end
  local row, label, lines, marks = tbl.rows[tbl.order[r]], 0, {}, {}
  for _, name in ipairs(tbl.names) do
    label = math.max(label, width_of(name))
  end
  for c, name in ipairs(tbl.names) do
    local text, pad = row[c].text, string.rep(" ", label - width_of(name))
    for i, part in ipairs(vim.split(text == "" and opts.null or text, "\n")) do
      local left, lnum = i == 1 and " " .. name .. pad or string.rep(" ", label + 1), #lines
      lines[lnum + 1] = left .. SEP .. part
      marks[#marks + 1] = { lnum, 0, #left, "OravimGridHeader" }
      marks[#marks + 1] = { lnum, #left, #left + #SEP, "OravimGridBorder" }
      if text == "" then marks[#marks + 1] = { lnum, #left + #SEP, #lines[lnum + 1], "OravimGridNull" } end
    end
  end
  local buf, win = open_float(lines, string.format("row %d/%d", r, #tbl.rows), marks)
  for lhs, n in pairs({ ["]r"] = 1, ["[r"] = -1 }) do
    vim.keymap.set("n", lhs, function()
      local target = r + n * vim.v.count1
      if tbl.rows[target] then
        api.nvim_win_close(win, true)
        show_record(tbl, target)
      end
    end, { buffer = buf })
  end
end

local keys = {
  { "w", move_col, 1, "Next column" },
  { "b", move_col, -1, "Previous column" },
  { "]]", move_tbl, 1, "Next result" },
  { "[[", move_tbl, -1, "Previous result" },
  { "<CR>", show_record, nil, "Show row vertically (]r / [r to step)" },
  { "K", show_cell, nil, "Show column info & full cell" },
  { "gs", toggle_sort, nil, "Sort by column" },
  { "za", toggle_width, nil, "Expand / shrink column" },
  { "zA", toggle_all_rows, nil, "Show all / cap rows" },
  { "yc", yank_kind, "cell", "Yank cell" },
  { "yr", yank_kind, "row", "Yank row (TSV)" },
  { "yA", yank_kind, "table", "Yank whole result (TSV)" },
  { "q", "<cmd>close<cr>", nil, "Close results" },
}

-- entry points

local function summarize(blocks, res)
  local msg, tables, rows = nil, 0, 0
  for _, b in ipairs(blocks) do
    if b.kind == "table" then
      tables, rows = tables + 1, rows + #b.rows
    else
      for _, l in ipairs(b.lines) do
        msg = msg or l:match("^%u%u%u?%d?%-%d+.*")
      end
    end
  end
  local time = res.duration and string.format("  %.3fs", res.duration) or ""
  if msg or not res.ok then return "%#OravimGridError# ✗ " .. (msg or "failed"):gsub("%%", "%%%%") .. time end
  local what = tables > 0
      and string.format("%s%d row%s", tables > 1 and (tables .. " results, ") or "", rows, rows == 1 and "" or "s")
    or "done"
  return "%#OravimGridOk# ✓ " .. what .. "%#OravimGridFooter#" .. time .. "%=g? help "
end

function M.active(buf)
  return states[buf] ~= nil
end

function M.clear(buf)
  states[buf] = nil
  if not api.nvim_buf_is_valid(buf) then return end
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, w in ipairs(fn.win_findbuf(buf)) do
    api.nvim_set_option_value("winbar", "", { win = w, scope = "local" })
  end
end

api.nvim_create_autocmd({ "WinScrolled", "WinResized" }, {
  group = group,
  callback = function()
    for buf in pairs(states) do
      for _, w in ipairs(fn.win_findbuf(buf)) do
        update_winbar(w)
      end
    end
  end,
})

function M.show(buf, win, res)
  local blocks = M.parse((not res.ok and res.stderr ~= "") and res.stderr or res.stdout)
  if #blocks == 0 then blocks = { { kind = "text", lines = { "(no output)" } } } end
  states[buf] = {
    blocks = blocks,
    summary = summarize(blocks, res),
    conn = res.conn,
    tables = M.extract_tables(res.sql, res.schema_owner),
  }
  if not vim.b[buf].oravim_grid then
    vim.b[buf].oravim_grid = true
    for _, k in ipairs(keys) do
      local rhs = k[3] ~= nil and function()
        k[2](k[3])
      end or k[2]
      vim.keymap.set("n", k[1], rhs, { buffer = buf, silent = true, nowait = true, desc = k[4] })
    end
    vim.keymap.set("n", "g?", function()
      local help = {}
      for i, k in ipairs(keys) do
        help[i] = string.format(" %-5s %s", k[1], k[4])
      end
      open_float(help, "Oravim results")
    end, { buffer = buf, desc = "Results help" })
    api.nvim_create_autocmd("BufWipeout", {
      group = group,
      buffer = buf,
      callback = function()
        states[buf] = nil
      end,
    })
  end

  local count = draw(buf)
  vim.wo[win].wrap, vim.wo[win].list, vim.wo[win].spell, vim.wo[win].cursorline = false, false, false, true
  vim.wo[win].number, vim.wo[win].relativenumber, vim.wo[win].signcolumn = false, false, "no"
  vim.wo[win].foldcolumn, vim.wo[win].statuscolumn, vim.wo[win].sidescrolloff = "0", "", 0
  if opts.auto_height and fn.winnr("$") > 1 then
    api.nvim_win_set_height(win, math.max(4, math.min(count + 1, math.floor(vim.o.lines * opts.auto_height))))
  end
  local lnum = blocks[1].kind == "table" and math.min(blocks[1].first_line, blocks[1].last_line) or 1
  api.nvim_win_call(win, function()
    fn.winrestview({ topline = 1, leftcol = 0, lnum = lnum, col = 1 })
  end)
  update_winbar(win)
end

return M
