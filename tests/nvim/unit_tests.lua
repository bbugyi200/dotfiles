local assert = require("busted").assert
local describe = require("busted").describe
local it = require("busted").it
local pending = require("busted").pending

describe("UNIT TEST:", function()
	-- P4: TEST: flexes bb_utils.delete_file()
	pending("bb_utils.delete_file()")
	-- P4: TEST: flexes bb_utils.copy_to_clipboard()
	pending("bb_utils.copy_to_clipboard()")

	it("selects tmux-osc52 on Linux inside tmux", function()
		local clipboard_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/config/clipboard.lua"
		local provider = assert(dofile(clipboard_path))
		local got = provider({ is_mac = false, tmux = true })

		assert.is_not_nil(got)
		assert.is_equal("tmux-osc52", got.name)
		assert.are.same({ "tmux", "load-buffer", "-w", "-" }, got.copy["+"])
		assert.are.same({ "tmux", "load-buffer", "-w", "-" }, got.copy["*"])
		assert.are.same({ "sh", "-c", "tmux save-buffer - 2>/dev/null || true" }, got.paste["+"])
		assert.are.same({ "sh", "-c", "tmux save-buffer - 2>/dev/null || true" }, got.paste["*"])
		assert.is_equal(0, got.cache_enabled)
	end)

	it("returns nil on macOS so Neovim keeps the native clipboard", function()
		local clipboard_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/config/clipboard.lua"
		local provider = assert(dofile(clipboard_path))

		assert.is_nil(provider({ is_mac = true, tmux = true }))
		assert.is_nil(provider({ is_mac = true, tmux = false }))
	end)

	it("returns nil on Linux outside tmux so Neovim keeps auto-detection", function()
		local clipboard_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/config/clipboard.lua"
		local provider = assert(dofile(clipboard_path))

		assert.is_nil(provider({ is_mac = false, tmux = false }))
	end)

	it("pins vim.g.clipboard from config.clipboard before UIEnter", function()
		local options_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/config/options.lua"
		local handle = assert(io.open(options_path, "r"))
		local contents = handle:read("*all")
		handle:close()

		local provider_at = contents:find('require%("config%.clipboard"%)', 1)
		local uienter_at = contents:find("UIEnter", 1, true)
		assert.is_truthy(provider_at)
		assert.is_truthy(uienter_at)
		assert.is_true(provider_at < uienter_at)
	end)

	it("configures sase-nvim completion and LSP explicitly", function()
		local sase_nvim_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/plugins/sase_nvim.lua"
		local old_sase_preload = package.preload.sase
		local old_sase_loaded = package.loaded.sase
		local setup_opts

		package.loaded.sase = nil
		package.preload.sase = function()
			return {
				setup = function(opts)
					setup_opts = opts
				end,
			}
		end

		local ok, plugin_spec = pcall(dofile, sase_nvim_path)
		if ok then
			plugin_spec[1].config()
		end

		package.preload.sase = old_sase_preload
		package.loaded.sase = old_sase_loaded

		assert.is_true(ok)
		assert.is_true(setup_opts.complete.keymap)
		assert.is_equal("auto", setup_opts.complete.completion_backend)
		assert.is_true(setup_opts.lsp.enabled)
	end)

	it("shims copilot-cmp is_available to use the method call", function()
		local copilot_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/plugins/copilot.lua"
		local old_bb_loaded = package.loaded.bb_utils
		local old_cmp_loaded = package.loaded["copilot_cmp"]
		local old_source_loaded = package.loaded["copilot_cmp.source"]
		local old_vim = _G.vim
		local setup_opts_seen

		package.loaded.bb_utils = {
			is_goog_machine = function()
				return false
			end,
		}
		package.loaded["copilot_cmp"] = {
			setup = function(opts)
				setup_opts_seen = opts
			end,
		}
		local fake_source = {}
		package.loaded["copilot_cmp.source"] = fake_source
		_G.vim = {
			lsp = {},
			api = {
				nvim_get_current_buf = function()
					return 0
				end,
			},
		}

		local ok, plugin_spec = pcall(dofile, copilot_path)
		local entry
		if ok then
			for _, spec in ipairs(plugin_spec) do
				if spec[1] == "zbirenbaum/copilot-cmp" then
					entry = spec
					break
				end
			end
		end
		assert.is_true(ok)
		assert.is_not_nil(entry)
		assert.is_not_nil(entry.config)
		entry.config(nil, entry.opts)

		assert.is_true(setup_opts_seen == entry.opts)

		local client = { name = "copilot", id = 7 }
		client.is_stopped = function(self)
			assert.is_true(self == client)
			return false
		end
		local fake_clients = { {} }
		_G.vim.lsp.get_clients = function(filter)
			assert.is_equal(0, filter.bufnr)
			assert.is_equal(7, filter.id)
			return fake_clients
		end
		assert.is_true(fake_source.is_available({ client = client }))

		local stopped_client = { name = "copilot", id = 7 }
		stopped_client.is_stopped = function(self)
			assert.is_true(self == stopped_client)
			return true
		end
		assert.is_false(fake_source.is_available({ client = stopped_client }))

		fake_clients = {}
		assert.is_false(fake_source.is_available({ client = client }))
		fake_clients = { {} }
		assert.is_true(fake_source.is_available({ client = client }))

		package.loaded.bb_utils = old_bb_loaded
		package.loaded["copilot_cmp"] = old_cmp_loaded
		package.loaded["copilot_cmp.source"] = old_source_loaded
		_G.vim = old_vim
	end)

	it("config.snipstop exposes scopes, excludes, missing-bin safety, and LSP filter", function()
		local nvim_lua = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua"
		local snipstop_path = nvim_lua .. "/config/snipstop.lua"
		local snipstop = assert(dofile(snipstop_path))

		assert.are.same({ "markdown", "codecompanion", "bugged", "yaml" }, snipstop.SCOPES)
		assert.is_equal("markdown,codecompanion,bugged,yaml", snipstop.SCOPE_STRING)
		assert.is_true(vim.tbl_contains(snipstop.EXPORT_EXCLUDES, "cb"))
		assert.is_true(vim.tbl_contains(snipstop.EXPORT_EXCLUDES, "cbb"))

		local tmp_dir = vim.fn.tempname()
		vim.fn.mkdir(tmp_dir, "p")
		local code_snips_path = tmp_dir .. "/snippets.code-snippets"
		vim.fn.writefile({
			"{",
			'  "demo": { "prefix": ["demo", "Demo"], "body": ["hello"], "scope": "markdown" },',
			'  "greet": { "prefix": "greet", "body": ["hi"] }',
			"}",
		}, code_snips_path)

		local triggers = snipstop.read_exported_triggers(code_snips_path)
		assert.is_true(triggers.demo)
		assert.is_true(triggers.Demo)
		assert.is_true(triggers.greet)
		assert.is_nil(triggers.cb)

		local empty_path = tmp_dir .. "/empty.code-snippets"
		vim.fn.writefile({ "{}" }, empty_path)
		assert.are.same({}, snipstop.read_exported_triggers(empty_path))
		assert.are.same({}, snipstop.read_exported_triggers(tmp_dir .. "/missing.code-snippets"))

		snipstop.set_exported_triggers(triggers)

		local old_get_clients = vim.lsp.get_clients
		local attached = {}
		vim.lsp.get_clients = function(filter)
			assert.is_equal("sase-macro-lsp", filter.name)
			return attached
		end

		local demo_entry = { word = "demo", label = "demo" }
		local cb_entry = { word = "cb", label = "cb" }
		local cbb_entry = {
			get_completion_item = function()
				return { word = "cbb", label = "cbb" }
			end,
		}
		local fence_entry = { word = "--", label = "--" }
		local local_entry = { word = "__snipstop_probe", label = "__snipstop_probe" }

		assert.is_true(snipstop.cmp_entry_filter(demo_entry, { bufnr = 0 }))
		assert.is_true(snipstop.cmp_entry_filter(cb_entry, { bufnr = 0 }))

		attached = { { id = 1, name = "sase-macro-lsp" } }
		assert.is_false(snipstop.cmp_entry_filter(demo_entry, { bufnr = 0 }))
		assert.is_true(snipstop.cmp_entry_filter(cb_entry, { bufnr = 0 }))
		assert.is_true(snipstop.cmp_entry_filter(cbb_entry, { bufnr = 0 }))
		assert.is_true(snipstop.cmp_entry_filter(fence_entry, { bufnr = 0 }))
		assert.is_true(snipstop.cmp_entry_filter(local_entry, { bufnr = 0 }))

		local old_exec = vim.fn.executable
		local old_home = vim.env.HOME
		vim.env.HOME = tmp_dir
		vim.fn.executable = function()
			return 0
		end
		assert.is_nil(snipstop.resolve_bin())
		assert.is_nil(snipstop.resolve_bin({ bin = tmp_dir .. "/nonexistent" }))

		vim.fn.executable = old_exec
		vim.env.HOME = old_home
		vim.lsp.get_clients = old_get_clients
		snipstop.set_exported_triggers({})
		vim.fn.delete(tmp_dir, "rf")
	end)

	it("wires config.snipstop into plugins.luasnip and plugins.cmp", function()
		local nvim_lua = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua"
		local luasnip_path = nvim_lua .. "/plugins/luasnip.lua"
		local cmp_path = nvim_lua .. "/plugins/cmp.lua"

		local old_ls_preload = package.preload.luasnip
		local old_ls_loaded = package.loaded.luasnip
		local old_types_preload = package.preload["luasnip.util.types"]
		local old_types_loaded = package.loaded["luasnip.util.types"]
		local old_from_lua_preload = package.preload["luasnip.loaders.from_lua"]
		local old_from_lua_loaded = package.loaded["luasnip.loaders.from_lua"]
		local old_snipstop_preload = package.preload["config.snipstop"]
		local old_snipstop_loaded = package.loaded["config.snipstop"]
		local old_keymap_set = vim.keymap.set

		local setup_called = false
		local from_lua_called = false

		package.loaded.luasnip = nil
		package.preload.luasnip = function()
			return {
				config = { setup = function() end },
				filetype_extend = function() end,
			}
		end
		package.loaded["luasnip.util.types"] = nil
		package.preload["luasnip.util.types"] = function()
			return { choiceNode = "choiceNode" }
		end
		package.loaded["luasnip.loaders.from_lua"] = nil
		package.preload["luasnip.loaders.from_lua"] = function()
			return {
				load = function()
					from_lua_called = true
				end,
			}
		end
		package.loaded["config.snipstop"] = nil
		package.preload["config.snipstop"] = function()
			return {
				setup = function()
					assert.is_true(from_lua_called)
					setup_called = true
				end,
			}
		end
		vim.keymap.set = function() end

		local ok_ls, ls_spec = pcall(dofile, luasnip_path)
		if ok_ls then
			ls_spec[1].init()
		end

		vim.keymap.set = old_keymap_set
		package.preload.luasnip = old_ls_preload
		package.loaded.luasnip = old_ls_loaded
		package.preload["luasnip.util.types"] = old_types_preload
		package.loaded["luasnip.util.types"] = old_types_loaded
		package.preload["luasnip.loaders.from_lua"] = old_from_lua_preload
		package.loaded["luasnip.loaders.from_lua"] = old_from_lua_loaded
		package.preload["config.snipstop"] = old_snipstop_preload
		package.loaded["config.snipstop"] = old_snipstop_loaded

		assert.is_true(ok_ls)
		assert.is_true(setup_called)

		local old_bb_preload = package.preload.bb_utils
		local old_bb_loaded = package.loaded.bb_utils
		local old_lspkind_preload = package.preload.lspkind
		local old_lspkind_loaded = package.loaded.lspkind
		local old_cmp_preload = package.preload.cmp
		local old_cmp_loaded = package.loaded.cmp
		local old_dap_preload = package.preload.cmp_dap
		local old_dap_loaded = package.loaded.cmp_dap
		local old_get_clients = vim.lsp.get_clients

		local snipstop = assert(dofile(nvim_lua .. "/config/snipstop.lua"))
		snipstop.set_exported_triggers({ demo = true })

		local cmp_setup_opts
		local confirmed_calls = 0
		local luasnip_expand_calls = 0
		local visible_flag = true
		local selected_entry = nil
		local entries_list = {}
		local lsp_clients = {}

		local fake_cmp = {
			ConfirmBehavior = { Replace = "replace" },
			lsp = { CompletionItemKind = { Snippet = 15 } },
			mapping = setmetatable({
				scroll_docs = function()
					return function() end
				end,
				abort = function()
					return function() end
				end,
				close = function()
					return function() end
				end,
				complete = function()
					return function() end
				end,
			}, {
				__call = function(_, fn)
					return fn
				end,
			}),
			config = {
				sources = function(s)
					return s
				end,
			},
			setup = setmetatable({
				cmdline = function() end,
				filetype = function() end,
			}, {
				__call = function(_, opts)
					cmp_setup_opts = opts
				end,
			}),
			visible = function()
				return visible_flag
			end,
			get_selected_entry = function()
				return selected_entry
			end,
			get_active_entry = function()
				return selected_entry
			end,
			get_entries = function()
				return entries_list
			end,
			confirm = function()
				confirmed_calls = confirmed_calls + 1
			end,
			select_next_item = function() end,
			select_prev_item = function() end,
		}

		package.loaded.bb_utils = { feedkeys = function() end }
		package.loaded.lspkind = {
			init = function() end,
			cmp_format = function()
				return function() end
			end,
		}
		package.loaded.cmp = fake_cmp
		package.loaded.cmp_dap = {
			is_dap_buffer = function()
				return false
			end,
		}
		package.loaded.luasnip = {
			expandable = function()
				return true
			end,
			expand = function()
				luasnip_expand_calls = luasnip_expand_calls + 1
			end,
			locally_jumpable = function()
				return false
			end,
			jump = function() end,
		}
		package.loaded["config.snipstop"] = snipstop
		vim.lsp.get_clients = function()
			return lsp_clients
		end

		local ok_cmp, cmp_spec = pcall(dofile, cmp_path)
		if ok_cmp then
			cmp_spec[1].config()
		end

		assert.is_true(ok_cmp)
		local luasnip_source
		for _, src in ipairs(cmp_setup_opts.sources) do
			if src.name == "luasnip" then
				luasnip_source = src
				break
			end
		end
		assert.is_not_nil(luasnip_source)
		assert.is_equal(snipstop.cmp_entry_filter, luasnip_source.entry_filter)

		-- When sase-macro-lsp is attached and entry is an exported LSP snippet, Tab and CR confirm LSP.
		lsp_clients = { { id = 1, name = "sase-macro-lsp" } }
		local lsp_demo_entry = {
			source = { name = "nvim_lsp" },
			word = "demo",
			get_completion_item = function()
				return { label = "demo", insertTextFormat = vim.lsp.protocol.InsertTextFormat.Snippet }
			end,
		}
		entries_list = { lsp_demo_entry }
		cmp_setup_opts.mapping["<Tab>"](function() end)
		assert.is_equal(1, confirmed_calls)
		assert.is_equal(0, luasnip_expand_calls)

		selected_entry = lsp_demo_entry
		cmp_setup_opts.mapping["<CR>"](function() end)
		assert.is_equal(2, confirmed_calls)
		assert.is_equal(0, luasnip_expand_calls)
		selected_entry = nil

		-- For Lua-only snippets (e.g. cb), Tab falls through to luasnip.expand().
		entries_list = {
			{
				source = { name = "nvim_lsp" },
				word = "cb",
				get_completion_item = function()
					return { label = "cb", insertTextFormat = vim.lsp.protocol.InsertTextFormat.Snippet }
				end,
			},
		}
		cmp_setup_opts.mapping["<Tab>"](function() end)
		assert.is_equal(2, confirmed_calls)
		assert.is_equal(1, luasnip_expand_calls)

		vim.lsp.get_clients = old_get_clients
		snipstop.set_exported_triggers({})
		package.preload.bb_utils = old_bb_preload
		package.loaded.bb_utils = old_bb_loaded
		package.preload.lspkind = old_lspkind_preload
		package.loaded.lspkind = old_lspkind_loaded
		package.preload.cmp = old_cmp_preload
		package.loaded.cmp = old_cmp_loaded
		package.preload.cmp_dap = old_dap_preload
		package.loaded.cmp_dap = old_dap_loaded
		package.preload.luasnip = old_ls_preload
		package.loaded.luasnip = old_ls_loaded
		package.preload["config.snipstop"] = old_snipstop_preload
		package.loaded["config.snipstop"] = old_snipstop_loaded
	end)

	it("preserves editor-owned and dynamic capabilities in _snip_utils.lua", function()
		local snip_utils_path = (os.getenv("PWD") or "") .. "/home/dot_config/nvim/lua/bb_utils/_snip_utils.lua"
		local old_ls_preload = package.preload.luasnip
		local old_ls_loaded = package.loaded.luasnip
		local old_fmt_preload = package.preload["luasnip.extras.fmt"]
		local old_fmt_loaded = package.loaded["luasnip.extras.fmt"]

		local captured = {}
		package.loaded.luasnip = {
			dynamic_node = function(pos, fn)
				return { kind = "dynamic", pos = pos, fn = fn }
			end,
			snippet = function(ctx, nodes)
				return { ctx = ctx, nodes = nodes }
			end,
			insert_node = function(pos, default)
				return { kind = "insert", pos = pos, default = default }
			end,
			text_node = function(val)
				return { kind = "text", val = val }
			end,
			snippet_node = function(_, nodes)
				return nodes
			end,
		}
		package.loaded["luasnip.extras.fmt"] = {
			fmt = function(str, nodes, opts)
				return { kind = "fmt", str = str, nodes = nodes, opts = opts }
			end,
			fmta = function(str, nodes)
				return { kind = "fmta", str = str, nodes = nodes }
			end,
		}

		local snip_utils = assert(dofile(snip_utils_path))
		local snippets = snip_utils.get_markdown_snippets()

		for _, entry in ipairs(snippets) do
			captured[entry.ctx.trig] = entry
		end

		assert.is_equal(31, #snippets)
		assert.is_not_nil(captured["cb"])
		assert.is_equal("dynamic", captured["cb"].nodes.nodes[2].kind)
		assert.is_not_nil(captured["cbb"])
		assert.is_equal("dynamic", captured["cbb"].nodes.nodes[2].kind)
		assert.is_not_nil(captured["--"])
		assert.is_equal(1001, captured["--"].ctx.priority)

		for _, auto_trig in ipairs({ "@e", "@u", "@@u", "@U", "@@U" }) do
			assert.is_not_nil(captured[auto_trig], "missing autosnippet " .. auto_trig)
			assert.is_equal("autosnippet", captured[auto_trig].ctx.snippetType)
		end

		package.preload.luasnip = old_ls_preload
		package.loaded.luasnip = old_ls_loaded
		package.preload["luasnip.extras.fmt"] = old_fmt_preload
		package.loaded["luasnip.extras.fmt"] = old_fmt_loaded
	end)
end)
