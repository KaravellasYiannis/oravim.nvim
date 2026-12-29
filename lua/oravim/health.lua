---Health checks for :checkhealth oravim.
---@class oravim.health
local M = {}

local health = vim.health

---Parse sqlplus version string (e.g. "Release 23.26.0.0.0").
---@param output string
---@return integer|nil major
---@return integer|nil minor
---@return string|nil full
local function parse_version(output)
    local full = (output or ""):match("Release%s+(%d+%.%d+[%d%.]*)")
    if not full then
        return nil, nil, nil
    end
    local major, minor = full:match("^(%d+)%.(%d+)")
    return tonumber(major), tonumber(minor), full
end

function M.check()
    health.start("oravim")

    if vim.fn.has("nvim-0.10") == 1 then
        local v = vim.version()
        health.ok(string.format("Neovim %d.%d.%d", v.major, v.minor, v.patch))
    else
        health.error("Neovim 0.10 or newer is required")
    end

    local oravim = require("oravim")
    local cfg = oravim.get_config()
    local cli = (cfg and cfg.cli) or "sqlplus"

    if vim.fn.executable(cli) ~= 1 then
        health.error(string.format("`%s` not found on PATH", cli), {
            "Install Oracle Instant Client / SQL*Plus or set `cli` in require('oravim').setup()",
        })
        return
    end

    local res = vim.system({ cli, "-V" }, { text = true }):wait()
    local out = (res.stdout or "") .. "\n" .. (res.stderr or "")
    local major, minor, full = parse_version(out)
    if not full then
        health.warn(string.format("`%s` found on PATH, but could not determine version", cli))
        return
    end

    local grid_enabled = cfg and cfg.results and cfg.results.grid and cfg.results.grid.enabled ~= false
    if major > 12 or (major == 12 and minor >= 2) then
        health.ok(string.format("`%s` %s (supports SET MARKUP CSV)", cli, full))
    elseif grid_enabled then
        health.warn(
            string.format("`%s` %s is older than 12.2 (SET MARKUP CSV requires 12.2+)", cli, full),
            { "Upgrade SQL*Plus, or set `results.grid.enabled = false` to use raw output" }
        )
    else
        health.ok(string.format("`%s` %s (grid disabled)", cli, full))
    end
end

return M
