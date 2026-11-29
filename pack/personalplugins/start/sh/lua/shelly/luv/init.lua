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

local function mkResolver(settings)
	return function(self, resolve)
		local function recursive_resolve(value)
			local ctx = resolve(value)
			if ctx then
				local args = {}
				for k, v in pairs(ctx.args) do
					args[k] = recursive_resolve(v)
				end
				ctx.args = args
				ctx.parent = recursive_resolve(ctx.parent) or ctx.parent
				return ctx
			else
				return value
			end
		end
		local ctx = recursive_resolve(self)
		local final = ctx
		ctx.meta.result = final
		return final
	end
end

local function mkOptionPasser(settings, resolve)
	return function(parent_meta)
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
		return { opts = opts }
	end
end

local function mkSpecialCallAction(settings, resolve)
	return function(SKIP, self, value)
		return self
	end
end

local function mkRootCall(settings)
	return function (self, first, ...)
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

local M = require("piper")()
local SECRET, REPLY = {}, {}
local function creator(new, ro, parent)
	local new_mt = getmetatable(new)
	new_mt.set_creator = nil
	local parent_mt = getmetatable(parent)

	new_mt.decorators = {}
	for k, v in pairs(parent_mt.decorators or {}) do
		new_mt.decorators[k] = v
	end

	new_mt.opts = {}

	ro.set_secrets(SECRET, REPLY)
	ro.set_creator(creator)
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
		f(new, parent, capabilities)
	end
end
getmetatable(M).set_creator(creator)
return M[nil]
