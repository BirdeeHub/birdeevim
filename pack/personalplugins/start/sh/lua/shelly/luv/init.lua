local uv
do
	local vim = (vim or {})
	uv = vim.uv or vim.loop
	if not uv then
		local ok, res = pcall(require, "luv")
		if ok then
			uv = res
		else
			error("shelly.luv backend requires luv (or neovim)\n" .. tostring(res))
		end
	end
end

local MP = ...
local base = (MP or "shelly.luv"):gsub("%.init$", "") .. "."
local lib = require(base .. "lib")(uv)

local MAX_TIMEOUT = 2 ^ 31 - 1

-- passed to :kill on the process handle
local SIG = {
	HUP = 1,
	INT = 2,
	KILL = 9,
	TERM = 15,
	-- STOP = 17,19,23
}

local function sorted_keys(t)
	local keys = {}
	for k in pairs(t) do
		table.insert(keys, k)
	end
	table.sort(keys)
	return keys
end

local function trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function collect_context_chain(ctx, resolve)
	local nodes = {}
	while ctx do
		table.insert(nodes, 1, ctx)
		ctx = resolve(ctx.parent)
	end
	return nodes
end

local function collect_chain(value, resolve)
	local ctx = resolve(value)
	if not ctx then
		return nil
	end
	return collect_context_chain(ctx, resolve)
end

local function mkResolver(settings)
	return function(self, resolve)
		return collect_chain(self, resolve)
	end
end

local function mkOptionPasser(settings, resolve)
	return function(parent_meta, ctx)
		local parent_opts = parent_meta.opts or {}
		local opts = {}
		for k, v in pairs(parent_opts) do
			if k ~= "env" then
				opts[k] = v
			end
		end
		opts.env = {}
		for k, v in pairs(parent_opts.env or {}) do
			opts.env[k] = v
		end
		-- we use the message table to store the result when uv.spawn callback returns it
		-- and check it for polling and waiting
		return { opts = opts }, {}
	end
end

local function mkSpecialCallAction(settings, resolve)
	local function mark(self, key, value)
		local ctx = resolve(self)
		ctx.cache[key] = value
	end
	local function append_mark(self, key, value)
		local ctx = resolve(self)
		local cache = ctx.cache
		cache[key] = cache[key] or {}
		table.insert(cache[key], value)
	end
	return function(SKIP, self, value)
		return self
	end
end

local function mkRootCall(settings)
	return function(self, first, ...)
		-- local mt = getmetatable(self)
		local n = select("#", ...)
		local ftype = type(first)
		if n == 0 then
			if ftype == "nil" then
				return self[nil]
			end
		end
		return self
	end
end

local function command_tostring(self)
	local mt = getmetatable(self)
	local result = mt.result
	if not result then
		result = self[nil]
	end
	return (tostring(result and result.output or "")):match("^%s*(.-)%s*$")
end

local SECRET, REPLY = {}, {}
return require("piper")(function(new, ro, parent)
	local new_mt = getmetatable(new)
	local parent_mt = getmetatable(parent)

	new_mt.decorators = {}
	for k, v in pairs(parent_mt.decorators or {}) do
		new_mt.decorators[k] = v
	end

	new_mt.opts = {}

	ro.set_secrets(SECRET, REPLY)
	ro.set_resolver(mkResolver(new_mt))
	ro.set_option_passer(mkOptionPasser(new_mt, ro.resolve))
	ro.set_special_call_action(mkSpecialCallAction(new_mt, ro.resolve))
	ro.set_meta("__newindex", ro.newindex("opts"))
	ro.set_child_meta("__newindex", ro.newindex("opts"))
	ro.set_child_meta("__tostring", command_tostring)
	ro.set_child_meta("__concat", function(a, b)
		return tostring(a) .. tostring(b)
	end)
	ro.set_meta("__call", mkRootCall(new_mt))

	local capabilities = {
		set_meta = ro.set_meta,
		get_meta = ro.get_meta,
		set_child_meta = ro.set_child_meta,
		get_extra_child_meta = ro.get_extra_child_meta,
	}
	for _, f in ipairs(new_mt.decorators) do
		f(new, capabilities, parent)
	end
end)
