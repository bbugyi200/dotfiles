--- Snipstop VS Code snippet export, live reload, and LSP deduplication.

---@class SnipstopMtime
---@field sec? integer
---@field nsec? integer

---@class SnipstopStat
---@field ino? integer
---@field size? integer
---@field type? string
---@field mtime? SnipstopMtime

---@class SnipstopHandle
---@field stop? fun(self: SnipstopHandle)
---@field close? fun(self: SnipstopHandle)
---@field is_closing? fun(self: SnipstopHandle): boolean

---@class SnipstopSystemResult
---@field code? integer
---@field signal? integer
---@field stdout? string
---@field stderr? string

---@class ConfigSnipstopOpts
---@field bin? string|false
---@field config_path? string
---@field export_path? string
---@field debounce_ms? integer

local M = {}

M.SCOPES = { "markdown", "codecompanion", "bugged", "yaml" }
M.SCOPE_STRING = "markdown,codecompanion,bugged,yaml"
M.EXPORT_EXCLUDES = { "cb", "cbb", "h" }

local DEFAULT_DEBOUNCE_MS = 150
local CLIENT_NAME = "sase-macro-lsp"

---@type table<string, boolean>
local exported_triggers = {}
---@type SnipstopHandle|nil
local debounce_timer = nil
local export_in_flight = false
---@type ConfigSnipstopOpts|nil
local pending_export_opts = nil
---@type fun(ok: boolean, res: SnipstopSystemResult|nil)[]
local pending_callbacks = {}
---@type SnipstopHandle[]
local watchers = {}
---@type integer|nil
local setup_augroup = nil
---@type string|nil
local last_export_fingerprint = nil

---@return table
local function get_uv()
	return vim.uv or vim.loop
end

---@param stat SnipstopStat|nil
---@return string|nil
local function fingerprint_from_stat(stat)
	if not stat then
		return nil
	end
	local mtime = stat.mtime or {}
	return string.format(
		"%s:%s:%s:%s",
		tostring(stat.ino or 0),
		tostring(mtime.sec or 0),
		tostring(mtime.nsec or 0),
		tostring(stat.size or 0)
	)
end

---@param path string
---@return string|nil
local function path_fingerprint(path)
	local uv = get_uv()
	return fingerprint_from_stat(uv.fs_stat(path))
end

---@param a SnipstopStat
---@param b SnipstopStat
---@return boolean
local function stat_is_newer(a, b)
	local am = a.mtime or {}
	local bm = b.mtime or {}
	if (am.sec or 0) ~= (bm.sec or 0) then
		return (am.sec or 0) > (bm.sec or 0)
	end
	return (am.nsec or 0) > (bm.nsec or 0)
end

---@param handle SnipstopHandle|nil
local function close_handle(handle)
	if not handle then
		return
	end
	pcall(function()
		if handle.stop then
			handle:stop()
		end
	end)
	pcall(function()
		if handle.is_closing and not handle:is_closing() and handle.close then
			handle:close()
		elseif handle.close then
			handle:close()
		end
	end)
end

--- Resolve the `snipstop` executable without spawning a login shell.
---
---@param opts? ConfigSnipstopOpts
---@return string|nil
function M.resolve_bin(opts)
	opts = opts or {}
	if opts.bin ~= nil then
		local explicit = opts.bin
		if type(explicit) == "string" and explicit ~= "" and vim.fn.executable(explicit) == 1 then
			return explicit
		end
		return nil
	end

	if vim.fn.executable("snipstop") == 1 then
		return "snipstop"
	end

	local home = vim.env.HOME or os.getenv("HOME") or ""
	---@type string[]
	local candidates = {}
	if home ~= "" then
		table.insert(candidates, home .. "/.cargo/bin/snipstop")
		table.insert(candidates, home .. "/bin/snipstop")
	end
	table.insert(candidates, "/opt/homebrew/bin/snipstop")
	table.insert(candidates, "/usr/local/bin/snipstop")

	for _, candidate in ipairs(candidates) do
		if vim.fn.executable(candidate) == 1 then
			return candidate
		end
	end

	return nil
end

--- Resolve the user's `snippets.yml` path.
---
---@param opts? ConfigSnipstopOpts
---@return string
function M.config_path(opts)
	opts = opts or {}
	if type(opts.config_path) == "string" and opts.config_path ~= "" then
		return opts.config_path
	end
	if type(vim.env.SNIPSTOP_CONFIG) == "string" and vim.env.SNIPSTOP_CONFIG ~= "" then
		return vim.env.SNIPSTOP_CONFIG
	end
	local xdg_config = vim.env.XDG_CONFIG_HOME
	if type(xdg_config) == "string" and xdg_config ~= "" then
		return xdg_config .. "/snipstop/snippets.yml"
	end
	local home = vim.env.HOME or os.getenv("HOME") or ""
	return home .. "/.config/snipstop/snippets.yml"
end

--- Resolve the generated VS Code snippets cache path.
---
---@param opts? ConfigSnipstopOpts
---@return string
function M.export_path(opts)
	opts = opts or {}
	if type(opts.export_path) == "string" and opts.export_path ~= "" then
		return opts.export_path
	end
	return vim.fn.stdpath("cache") .. "/snipstop/snippets.code-snippets"
end

--- Read exported snippet prefixes from {path} into a trigger lookup set.
---
---@param path string|nil
---@return table<string, boolean>
function M.read_exported_triggers(path)
	if type(path) ~= "string" or path == "" then
		return {}
	end

	local file = io.open(path, "r")
	if not file then
		return {}
	end
	local content = file:read("*a")
	file:close()

	if type(content) ~= "string" or content == "" then
		return {}
	end

	local ok, decoded = pcall(vim.json.decode, content)
	if not ok or type(decoded) ~= "table" then
		return {}
	end

	---@type table<string, boolean>
	local triggers = {}
	for _, entry in pairs(decoded) do
		if type(entry) == "table" and entry.prefix ~= nil then
			if type(entry.prefix) == "string" and entry.prefix ~= "" then
				triggers[entry.prefix] = true
			elseif type(entry.prefix) == "table" then
				for _, prefix in ipairs(entry.prefix) do
					if type(prefix) == "string" and prefix ~= "" then
						triggers[prefix] = true
					end
				end
			end
		end
	end

	return triggers
end

--- Return a shallow copy of the currently active exported triggers set.
---
---@return table<string, boolean>
function M.get_exported_triggers()
	---@type table<string, boolean>
	local copy = {}
	for trig, enabled in pairs(exported_triggers) do
		if enabled then
			copy[trig] = true
		end
	end
	return copy
end

--- Replace the in-memory exported triggers set (primarily for tests).
---
---@param triggers table<string, boolean>|nil
function M.set_exported_triggers(triggers)
	---@type table<string, boolean>
	local next_set = {}
	if type(triggers) == "table" then
		for trig, enabled in pairs(triggers) do
			if enabled and type(trig) == "string" and trig ~= "" then
				next_set[trig] = true
			end
		end
	end
	exported_triggers = next_set
end

--- Check whether `sase-macro-lsp` is attached to {bufnr}.
---
---@param bufnr? integer
---@return boolean
function M.is_sase_lsp_attached(bufnr)
	bufnr = bufnr or 0
	if not (vim and vim.lsp) then
		return false
	end

	local filter = { bufnr = bufnr, name = CLIENT_NAME }
	if type(vim.lsp.get_clients) == "function" then
		return #vim.lsp.get_clients(filter) > 0
	end
	if type(vim.lsp.get_active_clients) == "function" then
		return #vim.lsp.get_active_clients(filter) > 0
	end
	return false
end

---@param entry table|nil
---@return string[]
local function entry_trigger_candidates(entry)
	if type(entry) ~= "table" then
		return {}
	end
	---@type string[]
	local candidates = {}
	if type(entry.word) == "string" and entry.word ~= "" then
		table.insert(candidates, entry.word)
	end
	if type(entry.label) == "string" and entry.label ~= "" then
		table.insert(candidates, entry.label)
	end

	local item = nil
	if type(entry.get_completion_item) == "function" then
		local ok, resolved = pcall(entry.get_completion_item, entry)
		if ok and type(resolved) == "table" then
			item = resolved
		end
	elseif type(entry.completion_item) == "table" then
		item = entry.completion_item
	end

	if item then
		if type(item.word) == "string" and item.word ~= "" then
			table.insert(candidates, item.word)
		end
		if type(item.label) == "string" and item.label ~= "" then
			table.insert(candidates, item.label)
		end
	end
	return candidates
end

--- Check whether a completion entry matches an active exported Snipstop trigger.
---
---@param entry table|nil
---@return boolean
function M.is_exported_entry(entry)
	for _, candidate in ipairs(entry_trigger_candidates(entry)) do
		if exported_triggers[candidate] then
			return true
		end
	end
	return false
end

--- `nvim-cmp` entry filter for the `luasnip` source.
---
--- Hides exported Snipstop triggers when `sase-macro-lsp` is attached so LSP
--- entries (including `scopes.sase` and `.snipstop.yml` overrides) do not
--- duplicate `[snip]` items, while keeping Lua-only snippets active.
---
---@param entry table
---@param ctx? table
---@return boolean
function M.cmp_entry_filter(entry, ctx)
	local bufnr = 0
	if type(ctx) == "table" and type(ctx.bufnr) == "number" and ctx.bufnr >= 0 then
		bufnr = ctx.bufnr
	end
	if not M.is_sase_lsp_attached(bufnr) then
		return true
	end
	return not M.is_exported_entry(entry)
end

---@param path string
local function invalidate_luasnip_vscode_cache(path)
	local ok_data, loader_data = pcall(require, "luasnip.loaders.data")
	if ok_data and type(loader_data) == "table" and type(loader_data.vscodesnippets_cache) == "table" then
		local cache = loader_data.vscodesnippets_cache.cache
		if type(cache) == "table" then
			cache[path] = nil
			local ok_path, ls_path = pcall(require, "luasnip.util.path")
			if ok_path and type(ls_path) == "table" and type(ls_path.normalize) == "function" then
				local normalized = ls_path.normalize(path)
				if normalized then
					cache[normalized] = nil
				end
			end
		end
	end
end

--- Reload {path} in LuaSnip, prune invalidated entries, and clear cmp caches.
---
---@param path? string
---@return boolean
function M.reload(path)
	path = path or M.export_path()
	exported_triggers = M.read_exported_triggers(path)
	last_export_fingerprint = path_fingerprint(path)

	local ok_ls, ls = pcall(require, "luasnip")
	if ok_ls and ls then
		invalidate_luasnip_vscode_cache(path)
		local ok_loaders, loaders = pcall(require, "luasnip.loaders")
		if ok_loaders and loaders and type(loaders.reload_file) == "function" then
			pcall(loaders.reload_file, path)
		end

		local ok_coll, snippet_collection = pcall(require, "luasnip.session.snippet_collection")
		if ok_coll and snippet_collection then
			if type(snippet_collection.clean_invalidated) == "function" then
				snippet_collection.clean_invalidated({})
			end
			if type(snippet_collection.refresh_notify) == "function" then
				for _, ft in ipairs(M.SCOPES) do
					snippet_collection.refresh_notify(ft)
				end
				snippet_collection.refresh_notify("all")
			end
		end
	end

	local cmp_luasnip = package.loaded["cmp_luasnip"]
	if type(cmp_luasnip) == "table" and type(cmp_luasnip.clear_cache) == "function" then
		cmp_luasnip.clear_cache()
	end

	return true
end

---@param callbacks fun(ok: boolean, res: SnipstopSystemResult|nil)[]
---@param ok boolean
---@param res SnipstopSystemResult|nil
local function flush_callbacks(callbacks, ok, res)
	for _, cb in ipairs(callbacks) do
		pcall(cb, ok, res)
	end
end

---@param opts ConfigSnipstopOpts
local function run_export(opts)
	if export_in_flight then
		pending_export_opts = opts
		return
	end

	local callbacks = pending_callbacks
	pending_callbacks = {}

	local uv = get_uv()
	local bin = M.resolve_bin(opts)
	local cfg = M.config_path(opts)
	if not bin or not cfg or not uv.fs_stat(cfg) then
		flush_callbacks(callbacks, false, nil)
		return
	end

	local out = M.export_path(opts)
	local out_dir = vim.fn.fnamemodify(out, ":h")
	if out_dir ~= "" then
		vim.fn.mkdir(out_dir, "p")
	end

	export_in_flight = true
	local argv = {
		bin,
		"export",
		"--config",
		cfg,
		"--format",
		"vscode",
		"--vscode-scope",
		M.SCOPE_STRING,
		"--exclude",
		table.concat(M.EXPORT_EXCLUDES, ","),
		"--output",
		out,
	}

	local ok_sys, sys_err = pcall(vim.system, argv, { text = true }, function(res)
		local completed = res --[[@as SnipstopSystemResult|nil]]
		vim.schedule(function()
			export_in_flight = false
			local succeeded = type(completed) == "table" and completed.code == 0
			if succeeded then
				M.reload(out)
			end
			flush_callbacks(callbacks, succeeded, completed)

			if pending_export_opts then
				local next_opts = pending_export_opts
				pending_export_opts = nil
				run_export(next_opts)
			end
		end)
	end)

	if not ok_sys then
		export_in_flight = false
		flush_callbacks(callbacks, false, { code = -1, signal = 0, stderr = tostring(sys_err) })
	end
end

--- Debounced single-flight asynchronous export from `snippets.yml` to VS Code JSON.
---
---@param opts? ConfigSnipstopOpts|fun(ok: boolean, res: SnipstopSystemResult|nil)
---@param on_done? fun(ok: boolean, res: SnipstopSystemResult|nil)
function M.export_async(opts, on_done)
	if type(opts) == "function" then
		on_done = opts
		opts = {}
	end
	opts = opts or {}

	if type(on_done) == "function" then
		table.insert(pending_callbacks, on_done)
	end

	close_handle(debounce_timer)
	debounce_timer = nil

	local delay = opts.debounce_ms
	if delay == nil then
		delay = DEFAULT_DEBOUNCE_MS
	end

	if delay <= 0 then
		run_export(opts)
		return
	end

	local uv = get_uv()
	local timer = uv.new_timer()
	if not timer then
		run_export(opts)
		return
	end
	debounce_timer = timer
	timer:start(
		delay,
		0,
		vim.schedule_wrap(function()
			if debounce_timer == timer then
				debounce_timer = nil
			end
			close_handle(timer)
			run_export(opts)
		end)
	)
end

---@param dir string
---@param target_name string
---@param on_change fun()
local function watch_parent_dir(dir, target_name, on_change)
	if type(dir) ~= "string" or dir == "" then
		return
	end
	local uv = get_uv()
	local stat = uv.fs_stat(dir)
	if not stat or stat.type ~= "directory" then
		return
	end
	local handle = uv.new_fs_event()
	if not handle then
		return
	end
	local ok = pcall(handle.start, handle, dir, {}, function(err, filename)
		if err then
			return
		end
		if filename == nil or filename == target_name then
			vim.schedule(on_change)
		end
	end)
	if ok then
		table.insert(watchers, handle)
	else
		close_handle(handle)
	end
end

--- Stop active watchers, timers, and autocmds created by `setup`.
function M.teardown()
	close_handle(debounce_timer)
	debounce_timer = nil
	export_in_flight = false
	pending_export_opts = nil
	pending_callbacks = {}

	for _, handle in ipairs(watchers) do
		close_handle(handle)
	end
	watchers = {}

	if setup_augroup then
		pcall(vim.api.nvim_del_augroup_by_id, setup_augroup)
		setup_augroup = nil
	end
end

--- Initialize LuaSnip standalone loading, live reload watchers, and catch-up export.
---
---@param opts? ConfigSnipstopOpts
function M.setup(opts)
	M.teardown()
	opts = opts or {}

	local export_path = M.export_path(opts)
	local config_path = M.config_path(opts)
	local export_dir = vim.fn.fnamemodify(export_path, ":h")
	local export_name = vim.fn.fnamemodify(export_path, ":t")
	local config_dir = vim.fn.fnamemodify(config_path, ":h")
	local config_name = vim.fn.fnamemodify(config_path, ":t")

	if export_dir ~= "" then
		vim.fn.mkdir(export_dir, "p")
	end

	local ok_vscode, from_vscode = pcall(require, "luasnip.loaders.from_vscode")
	if ok_vscode and from_vscode and type(from_vscode.load_standalone) == "function" then
		from_vscode.load_standalone({
			path = export_path,
			lazy = true,
			fs_event_providers = { autocmd = true, libuv = true },
		})
	end

	exported_triggers = M.read_exported_triggers(export_path)
	last_export_fingerprint = path_fingerprint(export_path)

	local uv = get_uv()
	local augroup = vim.api.nvim_create_augroup("ConfigSnipstop", { clear = true })
	setup_augroup = augroup

	vim.api.nvim_create_autocmd("BufWritePost", {
		group = augroup,
		pattern = {
			config_path,
			"*/snipstop/snippets.yml",
			"*/dot_config/snipstop/snippets.yml",
		},
		callback = function()
			M.export_async(opts)
		end,
		desc = "Regenerate Snipstop VS Code snippets after saving snippets.yml",
	})

	vim.api.nvim_create_autocmd("FocusGained", {
		group = augroup,
		callback = function()
			local cfg_stat = uv.fs_stat(config_path)
			local exp_stat = uv.fs_stat(export_path)
			if cfg_stat and (not exp_stat or stat_is_newer(cfg_stat, exp_stat)) then
				M.export_async(opts)
				return
			end
			if exp_stat then
				local fp = fingerprint_from_stat(exp_stat)
				if fp ~= last_export_fingerprint then
					M.reload(export_path)
				end
			elseif next(exported_triggers) ~= nil then
				M.reload(export_path)
			end
		end,
		desc = "Sync Snipstop VS Code snippets when Neovim regains focus",
	})

	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = augroup,
		callback = function()
			M.teardown()
		end,
		desc = "Close Snipstop file watchers on exit",
	})

	watch_parent_dir(config_dir, config_name, function()
		M.export_async(opts)
	end)

	watch_parent_dir(export_dir, export_name, function()
		M.reload(export_path)
	end)

	local cfg_stat = uv.fs_stat(config_path)
	local exp_stat = uv.fs_stat(export_path)
	if cfg_stat and (not exp_stat or stat_is_newer(cfg_stat, exp_stat)) then
		local immediate_opts = vim.tbl_extend("force", opts, { debounce_ms = 0 })
		M.export_async(immediate_opts)
	end
end

return M
