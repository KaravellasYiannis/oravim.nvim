local M = {}

local function set(words)
  local out = {}
  for w in words:gmatch("%S+") do
    out[w] = true
  end
  return out
end

local commands = set(
  "accept archive attribute break btitle change clear col column compute conn connect copy def define desc describe disc disconnect edit exec execute exit get help host list password pause print prompt quit recover repfooter repheader run save set sho show shutdown spool start startup store timing ttitle undef undefine var variable whenever xquery"
)
local units = set("function procedure package trigger type")
local closers = { ["["] = "]", ["("] = ")", ["{"] = "}", ["<"] = ">" }
local starters = set("select with insert update delete merge create alter drop truncate grant revoke commit rollback")
local allow_before = set(
  "as is in union all except minus intersect from join then else loop return values into exists any some like by on and or not set where having when case"
)

local function strip(line, open)
  local out, pos = {}, 1
  while pos <= #line do
    if open then
      local _, stop = line:find(open, pos, true)
      if not stop then return table.concat(out), open end
      out[#out + 1], pos, open = " ", stop + 1, nil
    else
      local at = line:find("['\"/%-]", pos)
      if not at then
        out[#out + 1] = line:sub(pos)
        break
      end
      out[#out + 1] = line:sub(pos, at - 1)
      local ch, two = line:sub(at, at), line:sub(at, at + 1)
      if two == "--" then
        break
      elseif two == "/*" then
        open, pos = "*/", at + 2
      elseif ch == "'" then
        local b = line:sub(math.max(at - 3, 1), at - 1):lower()
        if b:match("^n?q$") or b:match("[^%w_$#]n?q$") then
          local m = line:sub(at + 1, at + 1)
          open, pos = (closers[m] or m) .. "'", at + 2
        else
          open, pos = "'", at + 1
        end
      elseif ch == '"' then
        open, pos = '"', at + 1
      else
        out[#out + 1], pos = ch, at + 1
      end
    end
  end
  return table.concat(out), open
end

local function is_block_start(lines, i)
  local code, open = {}, nil
  for n = i, math.min(i + 3, #lines) do
    code[#code + 1], open = strip(lines[n], open)
  end
  local head = table.concat(code, " "):lower():gsub("%s+", " "):gsub("^ ", "")
  local word = head:match("^%a+")
  if word == "begin" or word == "declare" or units[word] then return true end
  if word ~= "create" then return false end
  head = head:gsub("^create or replace ", "create "):gsub("^create n?o?n?editionable ", "create ")
  return units[head:match("^create (%a+)")] == true
end

local function depth_change(code)
  local change, words = 0, {}
  for w in code:lower():gmatch("[%a_][%w_$#]*") do
    words[#words + 1] = w
  end
  for i, w in ipairs(words) do
    if w == "begin" or (w == "case" and words[i - 1] ~= "end") then
      change = change + 1
    elseif w == "end" and words[i + 1] ~= "if" and words[i + 1] ~= "loop" then
      change = change - 1
    end
  end
  return change
end

local function starts_new_statement(code, prev_code, paren_depth)
  if paren_depth > 0 or not starters[code:lower():match("^%s*([%a_][%w_$#]*)")] then return false end
  local prev = vim.trim(prev_code)
  if prev == "" or prev:match("[(,=<>+%-*/|]$") then return false end
  return not allow_before[prev:lower():match("([%a_][%w_$#]*)%s*$")]
end

local function paren_delta(code)
  return select(2, code:gsub("%(", "")) - select(2, code:gsub("%)", ""))
end

function M.missing(lines)
  local diags, open, state, tail, prev_code = {}, nil, nil, nil, ""
  local block_depth, block_saw_begin, paren_depth = 0, false, 0

  local function report()
    if tail then diags[#diags + 1] = { line = tail, message = "Missing semicolon ';'" } end
  end
  local function reset()
    state, tail, prev_code, block_depth, block_saw_begin, paren_depth = nil, nil, "", 0, false, 0
  end
  local function start_stmt(i, code, trimmed)
    local first = trimmed:lower():match("^([%a_@][%w_$#]*)")
    if trimmed == "/" or (first and (commands[first] or first:sub(1, 1) == "@")) then return end
    if is_block_start(lines, i) then
      state, tail, block_depth = "block", i, depth_change(code)
      block_saw_begin = block_depth > 0
      if trimmed:match(";%s*$") and block_saw_begin and block_depth <= 0 then reset() end
    else
      state, tail, prev_code, paren_depth = "sql", i, code, math.max(0, paren_delta(code))
      if trimmed:match(";%s*$") then reset() end
    end
  end

  for i, raw in ipairs(lines) do
    local code
    code, open = strip(raw, open)
    local trimmed = vim.trim(code)
    if trimmed == "" then
    elseif state == nil then
      start_stmt(i, code, trimmed)
    elseif state == "block" then
      if trimmed == "/" then
        if prev_code ~= "" and not vim.trim(prev_code):match(";%s*$") then report() end
        reset()
      else
        tail, prev_code, block_depth = i, code, block_depth + depth_change(code)
        block_saw_begin = block_saw_begin or block_depth > 0
        if block_saw_begin and block_depth <= 0 and trimmed:match(";%s*$") then reset() end
      end
    elseif trimmed == "/" then
      reset()
    elseif starts_new_statement(code, prev_code, paren_depth) then
      report()
      reset()
      start_stmt(i, code, trimmed)
    else
      tail, prev_code, paren_depth = i, code, math.max(0, paren_depth + paren_delta(code))
      if trimmed:match(";%s*$") then reset() end
    end
  end

  if
    state == "sql"
    or (state == "block" and not (block_saw_begin and block_depth <= 0 and vim.trim(prev_code):match(";%s*$")))
  then
    report()
  end
  return diags
end

return M
