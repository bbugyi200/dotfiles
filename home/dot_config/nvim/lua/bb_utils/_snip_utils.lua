--- LuaSnip snippet utilities live here!
--
-- P1: Support comment prefix chars from snippets.
--   [ ] Add get_comment_chars() to snip_utils!
--   [ ] Use to generalize 'todu' snippet!
--   [ ] Add 'todc' to all.lua!
--   [ ] Add 'p0-4' snippets to all.lua!

local M = {}

--- Used to replicate UtilSnips' ${VISUAL} variable.
---
--- Factory function that constructs a "dynamic node function" which is
--- intended to be used as an argument to construct a dynamic node[[1]]. See
--- [[2]] for a better idea of what a "dynamic node function" looks like.
---
--- [[1]]: Example: `d(1, get_visual())`
--- [[2]]: https://github.com/L3MON4D3/LuaSnip/blob/master/DOC.md#dynamicnode
---
---@param indent_spaces? string One or more spaces which will be prepended to each selected line except the first.
---@param default_snippet_node? any The dynamic node function will return this snippet node if no text is selected.
---@return function # A "dynamic node function" (as described above).
function M.get_visual(indent_spaces, default_snippet_node)
	local ls = require("luasnip")
	local sn = ls.snippet_node
	local i = ls.insert_node
	local t = ls.text_node

	local function inner_get_visual(_, parent)
		---@type table<integer, string>
		local selected_text = parent.snippet.env.LS_SELECT_DEDENT
		if #selected_text > 0 then
			---@type table<integer, string>
			local text_table = {}
			for idx, value in ipairs(selected_text) do
				local val
				if idx > 1 and indent_spaces ~= nil then
					val = indent_spaces .. value
				else
					val = value
				end
				table.insert(text_table, val)
			end
			return sn(nil, { t(text_table), i(1) })
		else
			return default_snippet_node or sn(nil, i(1))
		end
	end

	return inner_get_visual
end

--- Returns a table of common snippets that can be used across multiple filetypes.
---@return table # A table of LuaSnip snippets
function M.get_markdown_snippets()
	local ls = require("luasnip")
	local d = ls.dynamic_node
	local s = ls.snippet
	local i = ls.insert_node
	local t = ls.text_node
	local fmt = require("luasnip.extras.fmt").fmt
	local fmta = require("luasnip.extras.fmt").fmta
	local editor_tool_name = "{insert_edit_into_file}"

	return {
		-- SNIPPET: -
		s({ trig = "-", desc = "Horizontal rule (---)" }, { t({ "---", "", "" }) }),
		-- SNIPPET: --
		s(
			{ trig = "--", priority = 1001, desc = "Fenced section (---/---)" },
			fmt(
				[[
      ---
      {}
      ---
      ]],
				{ i(1) }
			)
		),
		-- SNIPPET: ?
		s({ trig = "?", desc = "Can you ...?" }, { t("Can you "), i(1), t("?") }),
		-- SNIPPET: @e
		s({
			trig = "@e",
			desc = "Auto-snippet for @" .. editor_tool_name,
			snippetType = "autosnippet",
			hidden = true,
		}, { t("@" .. editor_tool_name) }),
		-- SNIPPET: @@u
		s({
			trig = "@@u",
			desc = "Use @" .. editor_tool_name .. " to...",
			snippetType = "autosnippet",
			hidden = true,
		}, {
			t("Use @" .. editor_tool_name .. " to "),
			i(1),
			t(
				". Output calls to the "
					.. editor_tool_name
					.. "() function provided by the "
					.. editor_tool_name
					.. " tool."
			),
		}),
		-- SNIPPET: @u
		s({
			trig = "@u",
			desc = "Use @" .. editor_tool_name .. " on...",
			snippetType = "autosnippet",
			hidden = true,
		}, { t("Use @" .. editor_tool_name .. " on ") }),
		-- SNIPPET: @@U
		s({
			trig = "@@U",
			desc = "Use @" .. editor_tool_name .. " on #{buffer}{watch} to...",
			snippetType = "autosnippet",
			hidden = true,
		}, {
			t("Use @" .. editor_tool_name .. " on #{buffer}{watch} to "),
			i(1),
			t(
				". Output calls to the "
					.. editor_tool_name
					.. "() function provided by the "
					.. editor_tool_name
					.. " tool."
			),
		}),
		-- SNIPPET: @U
		s({
			trig = "@U",
			desc = "Use @" .. editor_tool_name .. " on #{buffer}{watch} to...",
			snippetType = "autosnippet",
			hidden = true,
		}, { t("Use @" .. editor_tool_name .. " on #{buffer}{watch} to ") }),
		-- SNIPPET: agentm
		s(
			{ trig = "agentm", desc = "agent metadata panel" },
			{ t('the agent metadata panel on the "Agents" tab in sase\'s TUI') }
		),
		-- SNIPPET: bld
		s({ trig = "bld", desc = "Build failure" }, {
			t("Can you help me fix this build (see the build"),
			i(1),
			t(
				".txt file)? When you're done, run the appropriate `rabbit build` command, then fix the new"
					.. " failures (if any), and repeat until the command is successful."
			),
		}),
		-- SNIPPET: cb
		s(
			{ trig = "cb", desc = "A code block." },
			fmt(
				[[
      ```{}
      {}
      ```
    ]],
				{ i(1), d(2, M.get_visual()) }
			)
		),
		-- SNIPPET: cbb
		s(
			{ trig = "cbb", desc = "A code block." },
			fmt(
				[[
      ````{}
      {}
      ````
    ]],
				{ i(1), d(2, M.get_visual()) }
			)
		),
		-- SNIPPET: commit
		s(
			{ trig = "commit", desc = "commit skill" },
			{ t("Make sure to use your commit skill to commit any file changes you make to that repo.") }
		),
		-- SNIPPET: cps
		s(
			{ trig = "cps", desc = "Context / Problem / Solution" },
			fmt(
				[[
        **CONTEXT**
        * {context}

        **PROBLEM**
        * {problem}

        **SOLUTION**
        * {solution}
        ]],
				{
					context = i(1),
					problem = i(2),
					solution = i(3),
				}
			)
		),
		-- SNIPPET: cr
		s(
			{ trig = "cr", desc = "Critique change request help." },
			{ t("Can you help me address the Critique comments?") }
		),
		-- SNIPPET: er
		s(
			{ trig = "er", desc = "err_*.txt file explanation" },
			{ t("The err"), i(1), t(".txt file contains "), i(2, "the failure output"), t(".") }
		),
		-- SNIPPET: fii
		s({ trig = "fii", desc = "The ____ file" }, { t("The "), i(1), t(" file") }),
		-- SNIPPET: fixt
		s({ trig = "fixt", desc = "Can you help me fix this test?" }, { t("Can you help me fix this test?") }),
		-- SNIPPET: impl
		s({ trig = "impl", desc = "Can you help me implement...?" }, { t("Can you help me implement "), i(1), t("?") }),
		-- SNIPPET: loop
		s({ trig = "loop", desc = "Repeatedly run a command until it passed." }, {
			t("When you're done, run the `"),
			i(1),
			t("` command, then fix the new failures (if any), and repeat until the command is successful."),
		}),
		-- SNIPPET: phase
		s({ trig = "phase", desc = "Split into phases" }, {
			t(
				"This is a large piece of work that should be split into phases. I'll let"
					.. " you decide how many phases to create, but keep in mind that each phase will be completed"
					.. " by a distinct `claude` instance."
			),
		}),
		-- SNIPPET: pin
		s(
			{ trig = "pin", desc = "Describe pinned files." },
			{ t("I've pinned some other "), i(1), t(" files to help you figure this out.") }
		),
		-- SNIPPET: try
		s(
			{ trig = "try", desc = "Try again now that you have access to the ______ file." },
			{ t("Try again now that you have access to the "), i(1), t(" file.") }
		),
		-- SNIPPET: tryy
		s(
			{ trig = "tryy", desc = "Try again now that you have access to some more files." },
			{ t("Try again now that you have access to some more files.") }
		),
		-- SNIPPET: %if
		s(
			{ trig = "%if", desc = "Jinja2 if block" },
			fmta(
				[[
      {%% if <cond> %%}
      <body>
      {%% endif %%}
      ]],
				{
					cond = i(1),
					body = d(2, M.get_visual()),
				}
			)
		),
		-- SNIPPET: %ife
		s(
			{ trig = "%ife", desc = "Jinja2 if-else block" },
			fmta(
				[[
      {%% if <cond> %%}
      <if_body>
      {%% else %%}
      <else_body>
      {%% endif %%}
      ]],
				{
					cond = i(1),
					if_body = i(2),
					else_body = d(3, M.get_visual()),
				}
			)
		),
		-- SNIPPET: sb
		s(
			{ trig = "sb", desc = "Startblock section." },
			fmt(
				[===[
        ### Startblock Conditions

        ```
        Startblock:
            # STAGE 1: wait for LGTM on parent CL
            {cl} has LGTM
            all comments on {cl} are resolved
            # STAGE 2: add reviewer
            and then
            remember
            add reviewer {reviewer}
        ```
    ]===],
				{ cl = i(1), reviewer = i(2) },
				{ repeat_duplicates = true }
			)
		),
		-- SNIPPET: sbe
		s(
			{ trig = "sbe", desc = "Empty Startblock section." },
			fmt(
				[===[
        ### Startblock Conditions

        ```
        Startblock:
            # STAGE 1: {s1}
        ```
    ]===],
				{ s1 = i(1) }
			)
		),
		-- SNIPPET: tags
		s(
			{ trig = "tags", desc = "CL message template tags." },
			fmt(
				[===[
        AUTOSUBMIT_BEHAVIOR=SYNC_SUBMIT
        BUG={bug}
        MARKDOWN=true
        R={reviewer}
        STARTBLOCK_AUTOSUBMIT=yes
        WANT_LGTM=all
    ]===],
				{ bug = i(1), reviewer = i(2, "startblock") }
			)
		),
		-- SNIPPET: tst
		s({ trig = "tst", desc = "Test failure" }, {
			t("Can you help me fix this test (see the test"),
			i(1),
			t(
				".txt file)? When you're done, run the appropriate `rabbit test` command, then fix the new"
					.. " failures (if any), and repeat until the command is successful."
			),
		}),
		-- SNIPPET: yolo
		s(
			{ trig = "yolo", desc = "I'll let you figure out how to make this work reliablely." },
			{ t("I'll let you figure out how to make this work reliablely.") }
		),
	}
end

return M
