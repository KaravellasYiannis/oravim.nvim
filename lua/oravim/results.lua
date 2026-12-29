---Results window and buffer helpers.
---@class oravim.results
local grid = require("oravim.grid")

local M = {}

---@type table|nil
local ctx = nil
---@type integer|nil
local result_buf
---@type integer
local loader_token = 0
---@type string[]
local loader_frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
---@type integer
local loader_interval = 120

---Set shared context and configure grid options.
---@param options table|nil
function M.setup(options)
    ctx = options
    grid.setup(ctx and ctx.config and ctx.config.results and ctx.config.results.grid or nil)
end

---Send a notification using the configured notifier.
---@param msg string
---@param level? integer
local function notify(msg, level)
    if ctx and ctx.notify then
        ctx.notify(msg, level)
        return
    end
    vim.notify(msg, level or vim.log.levels.INFO, { title = "oravim" })
end

---Ensure a directory exists.
---@param path string
local function ensure_dir(path)
    if path ~= "" and vim.fn.isdirectory(path) == 0 then
        vim.fn.mkdir(path, "p")
    end
end

---Split output into lines, returning a fallback when empty.
---@param str? string
---@return string[]
local function split_lines(str)
    if not str or str == "" then
        return { "(no output)" }
    end
    return vim.split(str, "\n", { plain = true })
end

---Replace all lines in a buffer if it is valid.
---@param buf integer
---@param lines string[]
local function set_lines(buf, lines)
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then
        return
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
end

---Format the trailing status line for raw output mode.
---@param res { ok: boolean, duration?: number }
---@return string
local function build_footer(res)
    local status = res.ok and "" or "ERROR"
    if res.duration then
        return string.format("%s (%.3fs)", status, res.duration)
    end
    return status
end

---Build centered loader box lines for the given window size.
---@param frame string
---@param width? integer
---@param height? integer
---@return string[]
local function build_loading_lines(frame, width, height)
    local content = { string.format("Executing %s", frame) }
    local content_width = vim.api.nvim_strwidth(content[1])
    local pad_x = 1
    local inner_width = content_width + (pad_x * 2)
    local top = "┌" .. string.rep("─", inner_width) .. "┐"
    local mid = "│" .. string.rep(" ", pad_x) .. content[1] .. string.rep(" ", pad_x) .. "│"
    local bottom = "└" .. string.rep("─", inner_width) .. "┘"
    local box_lines = { top, mid, bottom }

    if not (width and height) then
        return box_lines
    end

    local box_height = #box_lines
    local box_width = vim.api.nvim_strwidth(top)
    local top_pad = math.max(math.floor((height - box_height) / 2), 0)
    local bottom_pad = math.max(height - box_height - top_pad, 0)
    local left_pad = math.max(math.floor((width - box_width) / 2), 0)
    local left_prefix = string.rep(" ", left_pad)

    local lines = {}
    for _ = 1, top_pad do
        lines[#lines + 1] = ""
    end
    for _, line in ipairs(box_lines) do
        lines[#lines + 1] = left_prefix .. line
    end
    for _ = 1, bottom_pad do
        lines[#lines + 1] = ""
    end
    return lines
end

---Find a window displaying the given buffer.
---@param buf integer
---@return integer|nil
local function find_result_window(buf)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == buf then
            return win
        end
    end
    return nil
end

---Open or reuse the results window for a buffer.
---@param buf integer
---@return integer win
local function open_window(buf)
    local current_win = vim.api.nvim_get_current_win()
    local win = find_result_window(buf)
    local focus = ctx and ctx.config and ctx.config.results and ctx.config.results.focus_on_execute
    if win then
        if focus then
            vim.api.nvim_set_current_win(win)
        end
    else
        vim.cmd("botright split")
        vim.api.nvim_win_set_buf(0, buf)
        win = vim.api.nvim_get_current_win()
        if not focus then
            vim.api.nvim_set_current_win(current_win)
        end
    end
    for name, value in pairs({
        relativenumber = false,
        number = false,
        colorcolumn = "",
    }) do
        vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
    end
    return win
end

---Create or reuse the results buffer.
---@return integer
local function ensure_buffer()
    if result_buf and vim.api.nvim_buf_is_valid(result_buf) then
        return result_buf
    end
    result_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(result_buf, "oravim://result")
    vim.bo[result_buf].bufhidden = "wipe"
    vim.bo[result_buf].swapfile = false
    vim.bo[result_buf].buftype = "nofile"
    vim.bo[result_buf].buflisted = false
    vim.bo[result_buf].filetype = "oravimout"
    vim.bo[result_buf].modifiable = false
    vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = result_buf,
        callback = function()
            result_buf = nil
            loader_token = loader_token + 1
        end,
    })
    return result_buf
end

---Get the current results buffer if it exists.
---@return integer|nil
function M.get_buffer()
    if result_buf and vim.api.nvim_buf_is_valid(result_buf) then
        return result_buf
    end
    return nil
end

---Advance the loader animation if the token matches.
---@param buf integer
---@param token integer
---@param index integer
local function update_loading(buf, token, index)
    if token ~= loader_token then
        return
    end
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then
        return
    end
    local win = find_result_window(buf)
    local width = win and vim.api.nvim_win_get_width(win) or nil
    local height = win and vim.api.nvim_win_get_height(win) or nil
    set_lines(buf, build_loading_lines(loader_frames[index], width, height))
    local next_index = (index % #loader_frames) + 1
    vim.defer_fn(function()
        update_loading(buf, token, next_index)
    end, loader_interval)
end

---Show the loading animation in the results buffer.
---@return integer buf Buffer handle for the results window.
function M.loading()
    local buf = ensure_buffer()
    open_window(buf)
    grid.clear(buf)
    loader_token = loader_token + 1
    update_loading(buf, loader_token, 1)
    return buf
end

---Stop the loading animation if it is running.
function M.stop_loading()
    loader_token = loader_token + 1
end

---Render a result payload into the results buffer.
---@param res { ok: boolean, stdout: string, stderr: string, duration?: number, grid?: boolean }
---@return integer buf Buffer handle for the results window.
function M.show(res)
    M.stop_loading()
    local buf = ensure_buffer()
    local win = open_window(buf)
    if res.grid then
        grid.show(buf, win, res)
        return buf
    end
    grid.clear(buf)
    local body = res.ok and res.stdout or (res.stderr ~= "" and res.stderr or res.stdout)
    local lines = split_lines(body)
    lines[#lines + 1] = ""
    lines[#lines + 1] = build_footer(res)
    set_lines(buf, lines)
    return buf
end

---Save the current results buffer to a temp file and open it in a new tab.
---@return string|nil
function M.save_to_temp()
    local buf = M.get_buffer()
    if not buf then
        notify("No results buffer to save", vim.log.levels.WARN)
        return nil
    end

    local default_dir = ctx.config.query.tmp_saved_dir
    local path = vim.fn.input("Temporarily save as: ", default_dir .. "/", "file")
    if not path or path == "" then
        notify("Save cancelled", vim.log.levels.INFO)
        return nil
    end

    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    ensure_dir(vim.fn.fnamemodify(path, ":p:h"))
    local ok, err = vim.fn.writefile(lines, path, "b")
    if ok ~= 0 then
        notify("Failed to save results: " .. (err or "unknown error"), vim.log.levels.ERROR)
        return nil
    end

    vim.cmd("tabnew " .. vim.fn.fnameescape(path))
    vim.bo.filetype = "oravimout"

    if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
    end

    notify("Results saved to " .. path)
    return path
end

return M
