local completion = require("oravim.completion")
local source, kind_map = {}, nil

local function get_kind(kind)
  if not kind_map then
    local ok, types = pcall(require, "blink.cmp.types")
    local k = ok and types and types.CompletionItemKind
    kind_map = k
        and {
          S = k.Module,
          T = k.Class,
          V = k.Interface,
          C = k.Field,
          A = k.Reference,
          P = k.Namespace or k.Module,
          M = k.Method or k.Function or k.Text,
          _ = k.Text,
        }
      or {}
  end
  return kind_map[kind] or kind_map._
end

function source.new(opts, config)
  return setmetatable({ opts = opts or {}, config = config or {} }, { __index = source })
end

function source:enabled()
  if type(self.opts.enable_in_context) == "function" and not self.opts.enable_in_context() then return false end
  if type(self.opts.filetypes) == "table" then return vim.tbl_contains(self.opts.filetypes, vim.bo.filetype) end
  return vim.bo.filetype == completion.get_filetype()
end

function source:get_trigger_characters()
  return { "." }
end

function source:get_completions(ctx, callback)
  local cancelled, base = false, ""
  if type(ctx.get_keyword) == "function" then
    base = ctx.get_keyword() or ""
  elseif ctx.bounds and ctx.line and (ctx.bounds.length or 0) > 0 then
    local s = ctx.bounds.start_col or 1
    base = ctx.line:sub(s, s + ctx.bounds.length - 1)
  end

  local opts = {
    buf = ctx.bufnr or vim.api.nvim_get_current_buf(),
    base = base,
    match_base = false,
    include_empty = true,
    schedule = false,
    line = ctx.line or vim.api.nvim_get_current_line(),
    col = (ctx.cursor or vim.api.nvim_win_get_cursor(0))[2],
  }

  local function send(with_updates)
    opts.on_update = with_updates and function()
      if not cancelled then send(false) end
    end or nil
    local ok, items = pcall(completion.collect, opts)
    local out = {}
    for _, item in ipairs(ok and items or {}) do
      out[#out + 1] = {
        label = item.word,
        kind = get_kind(item.kind),
        detail = item.info,
        labelDetails = (item.menu and item.menu ~= "") and { description = item.menu } or nil,
      }
    end
    callback({ items = out, is_incomplete_backward = false, is_incomplete_forward = false })
  end

  send(true)
  return function()
    cancelled = true
  end
end

return source
