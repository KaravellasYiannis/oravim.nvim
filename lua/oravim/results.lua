local grid = require("oravim.grid")
local api, fn = vim.api, vim.fn

local M, ctx, result_buf, loader_token = {}, nil, nil, 0
local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

function M.setup(options)
  ctx = options
  grid.setup(ctx and ctx.config and ctx.config.results and ctx.config.results.grid or nil)
end

local function notify(msg, level)
  if ctx and ctx.notify then return ctx.notify(msg, level) end
  vim.notify(msg, level or vim.log.levels.INFO, { title = "oravim" })
end

local function set_lines(buf, lines)
  if not (buf and api.nvim_buf_is_valid(buf)) then return end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function open_window(buf)
  local cur, win = api.nvim_get_current_win(), fn.win_findbuf(buf)[1]
  local focus = ctx and ctx.config and ctx.config.results and ctx.config.results.focus_on_execute
  if win then
    if focus then api.nvim_set_current_win(win) end
  else
    vim.cmd("botright split")
    api.nvim_win_set_buf(0, buf)
    win = api.nvim_get_current_win()
    if not focus then api.nvim_set_current_win(cur) end
  end
  vim.wo[win].relativenumber, vim.wo[win].number, vim.wo[win].colorcolumn = false, false, ""
  return win
end

local function ensure_buffer()
  if result_buf and api.nvim_buf_is_valid(result_buf) then return result_buf end
  result_buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_name(result_buf, "oravim://result")
  vim.bo[result_buf].bufhidden, vim.bo[result_buf].swapfile, vim.bo[result_buf].buftype = "wipe", false, "nofile"
  vim.bo[result_buf].buflisted, vim.bo[result_buf].filetype, vim.bo[result_buf].modifiable = false, "oravimout", false
  api.nvim_create_autocmd("BufWipeout", {
    buffer = result_buf,
    callback = function()
      result_buf, loader_token = nil, loader_token + 1
    end,
  })
  return result_buf
end

function M.get_buffer()
  return (result_buf and api.nvim_buf_is_valid(result_buf)) and result_buf or nil
end

local function tick_loader(buf, token, idx)
  if token ~= loader_token or not (buf and api.nvim_buf_is_valid(buf)) then return end
  local content = "Executing " .. frames[idx]
  local bar = string.rep("─", api.nvim_strwidth(content) + 2)
  local box = { "┌" .. bar .. "┐", "│ " .. content .. " │", "└" .. bar .. "┘" }
  local win, lines = fn.win_findbuf(buf)[1], box
  if win then
    local w, h = api.nvim_win_get_width(win), api.nvim_win_get_height(win)
    local tp, pad =
      math.max(math.floor((h - 3) / 2), 0),
      string.rep(" ", math.max(math.floor((w - api.nvim_strwidth(box[1])) / 2), 0))
    lines = {}
    for _ = 1, tp do
      lines[#lines + 1] = ""
    end
    for _, l in ipairs(box) do
      lines[#lines + 1] = pad .. l
    end
    for _ = 1, math.max(h - 3 - tp, 0) do
      lines[#lines + 1] = ""
    end
  end
  set_lines(buf, lines)
  vim.defer_fn(function()
    tick_loader(buf, token, (idx % #frames) + 1)
  end, 120)
end

function M.loading()
  local buf = ensure_buffer()
  open_window(buf)
  grid.clear(buf)
  loader_token = loader_token + 1
  tick_loader(buf, loader_token, 1)
  return buf
end

function M.stop_loading()
  loader_token = loader_token + 1
end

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
  local lines = (body and body ~= "") and vim.split(body, "\n", { plain = true }) or { "(no output)" }
  local status = res.ok and "" or "ERROR"
  lines[#lines + 1], lines[#lines + 2] =
    "", res.duration and string.format("%s (%.3fs)", status, res.duration) or status
  set_lines(buf, lines)
  return buf
end

function M.save_to_temp()
  local buf = M.get_buffer()
  if not buf then return notify("No results buffer to save", vim.log.levels.WARN) end
  local path = fn.input("Temporarily save as: ", ctx.config.query.tmp_saved_dir .. "/", "file")
  if not path or path == "" then return notify("Save cancelled", vim.log.levels.INFO) end
  local dir = fn.fnamemodify(path, ":p:h")
  if dir ~= "" then fn.mkdir(dir, "p") end
  local ok, err = fn.writefile(api.nvim_buf_get_lines(buf, 0, -1, false), path, "b")
  if ok ~= 0 then return notify("Failed to save results: " .. (err or "unknown error"), vim.log.levels.ERROR) end
  vim.cmd("tabnew " .. fn.fnameescape(path))
  vim.bo.filetype = "oravimout"
  if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end
  notify("Results saved to " .. path)
  return path
end

return M
