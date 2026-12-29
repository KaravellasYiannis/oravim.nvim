---Lightweight SQL/PLSQL statement scanner for missing-semicolon diagnostics.
---@class oravim.statements
local M = {}

local function set(words)
    local out = {}
    for word in words:gmatch("%S+") do
        out[word] = true
    end
    return out
end

-- SQL*Plus commands take one line and need no semicolon.
local commands = set([[
    accept archive attribute break btitle change clear col column compute conn connect copy
    def define desc describe disc disconnect edit exec execute exit get help host list password pause print
    prompt quit recover repfooter repheader run save set sho show shutdown spool start startup store timing
    ttitle undef undefine var variable whenever xquery
]])

local units = set("function procedure package trigger type")
local closers = { ["["] = "]", ["("] = ")", ["{"] = "}", ["<"] = ">" }

-- Keywords that start a new top-level SQL statement when the previous line didn't expect a subquery/clause.
local starters = set("select with insert update delete merge create alter drop truncate grant revoke commit rollback")
local allow_before_starter = set([[
    as is in union all except minus intersect from join then else loop return values into exists
    any some like by on and or not set where having when case
]])

---Blank out strings, quoted identifiers, and comments.
---@param line string
---@param open string|nil
---@return string code
---@return string|nil open
local function strip(line, open)
    local out, pos = {}, 1
    while pos <= #line do
        if open then
            local _, stop = line:find(open, pos, true)
            if not stop then
                return table.concat(out), open
            end
            out[#out + 1] = " "
            pos, open = stop + 1, nil
        else
            local at = line:find("['\"/%-]", pos)
            if not at then
                out[#out + 1] = line:sub(pos)
                break
            end
            out[#out + 1] = line:sub(pos, at - 1)
            local two = line:sub(at, at + 1)
            if two == "--" then
                break
            elseif two == "/*" then
                open, pos = "*/", at + 2
            elseif line:sub(at, at) == "'" then
                local before = line:sub(math.max(at - 3, 1), at - 1):lower()
                if before:match("^n?q$") or before:match("[^%w_$#]n?q$") then
                    local mark = line:sub(at + 1, at + 1)
                    open, pos = (closers[mark] or mark) .. "'", at + 2
                else
                    open, pos = "'", at + 1
                end
            elseif line:sub(at, at) == '"' then
                open, pos = '"', at + 1
            else
                out[#out + 1] = line:sub(at, at)
                pos = at + 1
            end
        end
    end
    return table.concat(out), open
end

---Check whether lines starting at index `i` open a PL/SQL block.
---@param lines string[]
---@param i integer
---@return boolean
local function is_block_start(lines, i)
    local code, open = {}, nil
    for n = i, math.min(i + 3, #lines) do
        code[#code + 1], open = strip(lines[n], open)
    end
    local head = table.concat(code, " "):lower():gsub("%s+", " "):gsub("^ ", "")
    local word = head:match("^%a+")
    if word == "begin" or word == "declare" then
        return true
    elseif units[word] then
        return true
    elseif word ~= "create" then
        return false
    end
    head = head:gsub("^create or replace ", "create "):gsub("^create n?o?n?editionable ", "create ")
    local unit = head:match("^create (%a+)")
    return unit ~= nil and units[unit] == true
end

---Net BEGIN/CASE nesting delta on one stripped line.
---@param code string
---@return integer
local function depth_change(code)
    local change, previous, words = 0, nil, {}
    for word in code:lower():gmatch("[%a_][%w_$#]*") do
        words[#words + 1] = word
    end
    for i, word in ipairs(words) do
        if word == "begin" or (word == "case" and previous ~= "end") then
            change = change + 1
        elseif word == "end" and words[i + 1] ~= "if" and words[i + 1] ~= "loop" then
            change = change - 1
        end
        previous = word
    end
    return change
end

---Check whether a stripped line starts a new statement while inside an unterminated SQL statement.
---@param code string
---@param prev_code string
---@param paren_depth integer
---@return boolean
local function starts_new_statement(code, prev_code, paren_depth)
    if paren_depth > 0 then
        return false
    end
    local first = code:lower():match("^%s*([%a_][%w_$#]*)")
    if not first or not starters[first] then
        return false
    end
    local trimmed_prev = vim.trim(prev_code)
    if trimmed_prev == "" then
        return false
    end
    if trimmed_prev:match("[(,=<>+%-*/|]$") then
        return false
    end
    local last_word = trimmed_prev:lower():match("([%a_][%w_$#]*)%s*$")
    if last_word and allow_before_starter[last_word] then
        return false
    end
    return true
end

---Count net parenthesis depth delta in stripped code.
---@param code string
---@return integer
local function paren_delta(code)
    local _, opens = code:gsub("%(", "")
    local _, closes = code:gsub("%)", "")
    return opens - closes
end

---Find statements that are missing a terminating semicolon.
---@param lines string[]
---@return { line: integer, message: string }[]
function M.missing(lines)
    local diagnostics = {}
    local open = nil
    local state = nil -- nil | "sql" | "block"
    local tail = nil
    local prev_code = ""
    local block_depth = 0
    local block_saw_begin = false
    local paren_depth = 0

    local function report_missing()
        if tail then
            diagnostics[#diagnostics + 1] = {
                line = tail,
                message = "Missing semicolon ';'",
            }
        end
    end

    local function reset()
        state = nil
        tail = nil
        prev_code = ""
        block_depth = 0
        block_saw_begin = false
        paren_depth = 0
    end

    for i, raw in ipairs(lines) do
        local code
        code, open = strip(raw, open)
        local trimmed = vim.trim(code)

        if trimmed == "" then
            -- Blank line or comment-only line; continue current statement
        elseif state == nil then
            local first = trimmed:lower():match("^([%a_@][%w_$#]*)")
            if trimmed == "/" then
                -- standalone slash, ignore
            elseif first and (commands[first] or first:sub(1, 1) == "@") then
                -- single-line sqlplus command, no semicolon required
            elseif is_block_start(lines, i) then
                state = "block"
                tail = i
                block_depth = depth_change(code)
                block_saw_begin = block_depth > 0
                if trimmed:match(";%s*$") and block_saw_begin and block_depth <= 0 then
                    reset()
                end
            else
                state = "sql"
                tail = i
                prev_code = code
                paren_depth = math.max(0, paren_delta(code))
                if trimmed:match(";%s*$") then
                    reset()
                end
            end
        elseif state == "block" then
            if trimmed == "/" then
                -- Block closed with /; check if previous code ended with ;
                if prev_code ~= "" and not vim.trim(prev_code):match(";%s*$") then
                    report_missing()
                end
                reset()
            else
                tail = i
                prev_code = code
                local delta = depth_change(code)
                block_depth = block_depth + delta
                if block_depth > 0 then
                    block_saw_begin = true
                end
                if block_saw_begin and block_depth <= 0 and trimmed:match(";%s*$") then
                    reset()
                end
            end
        elseif state == "sql" then
            if trimmed == "/" then
                reset()
            elseif starts_new_statement(code, prev_code, paren_depth) then
                report_missing()
                reset()
                -- Re-process this line as the start of the next statement
                local first = trimmed:lower():match("^([%a_@][%w_$#]*)")
                if first and (commands[first] or first:sub(1, 1) == "@") then
                    -- command
                elseif is_block_start(lines, i) then
                    state = "block"
                    tail = i
                    block_depth = depth_change(code)
                    block_saw_begin = block_depth > 0
                else
                    state = "sql"
                    tail = i
                    prev_code = code
                    paren_depth = math.max(0, paren_delta(code))
                    if trimmed:match(";%s*$") then
                        reset()
                    end
                end
            else
                tail = i
                prev_code = code
                paren_depth = math.max(0, paren_depth + paren_delta(code))
                if trimmed:match(";%s*$") then
                    reset()
                end
            end
        end
    end

    if state == "sql" then
        report_missing()
    elseif state == "block" and not (block_saw_begin and block_depth <= 0 and vim.trim(prev_code):match(";%s*$")) then
        report_missing()
    end

    return diagnostics
end

return M
