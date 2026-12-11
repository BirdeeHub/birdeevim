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
local unpack_ = unpack or table.unpack
local function pack(...)
	return { n = select("#", ...), ... }
end

local MAX_TIMEOUT = 2 ^ 31 - 1

-- passed to :kill on the process handle
local SIG = {
	HUP = 1,
	INT = 2,
	KILL = 9,
	TERM = 15,
	-- STOP = 17,19,23
}

local function trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- args from ctx is like pack result
-- options_no_io.args should not be
-- stdio stuff gets collected in its own table, the call_chain function takes those and the options_no_io to make final uv.spawn options, and path and on_exit too obviously are to be passed directly
---@param ctx { args: table, meta: table, name: string, cache: table, inputs: table[], env_directives: table[], directives: table[], parent: table, from_call: boolean, }
---@return { path: string, opts_no_io: table, on_exit: function, cache: table, meta: table, stdio: table }
local function fixup_last_command(ctx)
	local exits = {}
	local stdio = { [0] = ctx.inputs }
	for _, v in ipairs(ctx.directives) do
		local ntype = type(v.name)
		if ntype == "function" then
			table.insert(exits, v.name)
		elseif ntype == "userdata" then
			local fdlist = stdio[1] or {}
			table.insert(fdlist, v)
			stdio[1] = fdlist
		elseif ntype == "number" then
			local fdlist = stdio[v.name] or {}
			table.insert(fdlist, v)
			stdio[v.name] = fdlist
		else
			error("invalid directive of type " .. ntype)
		end
	end
	local opts = ctx.meta.opts or {}
	local env = {}
	for _, v in ipairs(ctx.env_directives) do
		for k, val in pairs(v.name or {}) do
			env[k] = val
		end
	end
	for k, v in pairs(opts.env or {}) do
		env[k] = v
	end
	local args = {}
	local args_og = ctx.args
	for i = 1, ctx.args.n do
		local v = args_og[i]
		if v then
			table.insert(args, tostring(v))
		end
	end
	local opts_no_io = {
		args = args,
		env = env,
		cwd = opts.cwd,
		uid = opts.uid,
		gid = opts.gid,
		hide = opts.hide,
		hide_console = opts.hide_console,
		hide_gui = opts.hide_gui,
		verbatim = opts.verbatim,
		detached = opts.detached,
	}
	local on_exit = function (...)
		for _, f in ipairs(exits) do
			f(...)
		end
	end
	return { path = ctx.name, opts_no_io = opts_no_io, stdio = stdio, meta = ctx.meta, cache = ctx.cache, on_exit = on_exit }
end

-- for indexed items other than commands:
-- directives define for the previous command
-- they should be integer keys for fd,
-- if no directive, pass only 1
-- if true or not called then it says "pass this one", so [2] and no [1] means pass only 2, [1][2] means pass both (use same pipe for both)
-- if called with false it says don't pass this pipe on.
-- if called with an integer it says use this integer fd from the parent process, maybe prevents it from being passed on though, if so, if done on 1, 2 will be passed by default instead unless marked false
-- if called with a pipe it says use this pipe for this one, maybe prevents it from being passed on though, if so, if done on 1, 2 will be passed by default instead unless marked false, could maybe have a second arg telling it whether to tee to it or just use it and not pass it on?
-- function directives should end up as on_exit, allows multiple
-- [0](something) is not attached to the previous one but the next one.
-- [pipe] is also the same as [0](pipe), except a hanging [pipe] at the end is the same as [1](thatpipe)
-- [command] is also the same as [0](command)
-- command args accept only strings, calls tostring on them, inputs and outputs are all handled via indexing
-- table directives which are not commands should be env tables, and should apply to the next command like inputs
local function collect_context_chain(ctx, resolve)
	local nodes = {}
	local last_cmd
	local directives = {}
	while ctx do
		local ntype = type(ctx.name)
		if ntype == "userdata" then
			if last_cmd then
				table.insert(last_cmd.inputs, 1, ctx)
			else
				table.insert(directives, 1, ctx)
			end
		elseif ntype == "string" then
			if last_cmd then
				local processed = fixup_last_command(last_cmd)
				table.insert(nodes, 1, processed)
				last_cmd = ctx
			else
				last_cmd = ctx
			end
			last_cmd.inputs = {}
			last_cmd.env_directives = {}
			last_cmd.directives = directives
			directives = {}
		elseif ntype == "table" then
			if last_cmd then
				local context = resolve(ctx.name)
				if context then
					ctx.collected_context = collect_context_chain(context, resolve)
					table.insert(last_cmd.inputs, 1, ctx)
				else
					table.insert(last_cmd.env_directives, 1, ctx)
				end
			else
				error("env (and also input or fd 0) directives appear before their associated command, unlike other directives, and may not appear last after all other commands")
			end
		elseif ntype == "number" and ctx.name == 0 then
			if last_cmd then
				table.insert(last_cmd.inputs, 1, ctx)
			else
				error("input or fd 0 (as well as env) directives appear before their associated command, unlike other directives, and may not appear last after all other commands")
			end
		else
			table.insert(directives, 1, ctx)
		end
		ctx = resolve(ctx.parent)
	end
	if last_cmd then
		local processed = fixup_last_command(last_cmd)
		table.insert(nodes, 1, processed)
	end
	if next(directives) then
		error("all directives other than env and input (fd 0) directives appear after their associated command and may not appear first before all other commands")
	end
	return nodes
end

-- TODO: this should iterate along the list and setup, connect, and call uv.spawn definitions
-- if cache, should use the cached write and store in ctx.cache.outputs[fdnum]
-- validate and follow the directives in stdio table to create the final stdio table for uv.spawn,
-- dont forget about the other non directive options from meta.opts too
-- should create a final result table meta.result on the last one,
-- which will contain done = "timeout"|boolean|nil
-- and if done will also contain the final stdout stderr and exitcode and signal
-- calling the stdout and stderr functions should return the raw output pipes from cache and disable getting the string form unless a second true argument is provided in which case it sets up a cached pipe so that it can do both
-- dont forget to insert the desired outputs from the previous command first in the inputs for the next one here

---@param context_chain ({ path: string, opts_no_io: table, on_exit: function, cache: table, meta: table, stdio: table })[]
local function call_chain(context_chain)
end

local function mkResolver(settings)
	return function(self, resolve)
		local ctx = resolve(self)
		if not ctx then
			return nil
		end
		local chain = collect_context_chain(ctx, resolve)
		call_chain(chain)
		-- return self because then you either poll or wait for the result
		-- or maybe optionally grab the raw output and error pipes?
		-- (Maybe with MITM listeners on them for caching purposes?)
		-- NOTE: for debug purposes, until this actually runs something, it returns the chain
		-- once it runs something, then it needs to return self
		return chain
	end
end

local function mkSpecialCallAction(settings, resolve)
	return function(SKIP, self, first, ...)
		local ftype = type(first)
		-- this one should be a function that receives self to set options on, and if it returns nil it returns self, otherwise it returns whatever it returns
		if ftype == "function" then
			local res = pack(first(self))
			if res[1] then
				return unpack_(res, 1, res.n)
			end
		elseif ftype == "table" then -- env, shallow copy into opts.env
			local MT = getmetatable(self)
			local env = (MT.opts or {}).env or {}
			MT.opts = MT.opts or {}
			for k, v in pairs(first) do
				env[k] = v
			end
			MT.opts.env = env
		elseif first == "cache" then -- whether to cache and reuse stdout and stderr in a chain for the next command or reading via one of the below commands
			local argn = select("#", ...)
			local MT = getmetatable(self)
			local opts = MT.opts or {}
			opts.to_cache = opts.to_cache or {}
			if argn == 0 then
				opts.to_cache[1] = true
				opts.to_cache[2] = true
			else
				for i = 1, argn do
					local v = select(i, ...)
					if type(v) == "number" then
						opts.to_cache[v] = true
					end
				end
			end
			MT.opts = opts
		elseif first == "on_exit" then -- takes 1 arg, same as the function type directive
			local fn = ({ ... })[1]
			if type(fn) == "function" then
				local MT = getmetatable(self)
				local exits = (MT.opts or {}).on_exit_hooks or {}
				table.insert(exits, fn)
				MT.opts = MT.opts or {}
				MT.opts.on_exit_hooks = exits
			end
		elseif first == "clean_env" then -- don't inherit the env from process for this process
			local MT = getmetatable(self)
			MT.opts = MT.opts or {}
			MT.opts.clean_env = true
		elseif first == "detach" then -- sets detached for spawn
			local MT = getmetatable(self)
			MT.opts = MT.opts or {}
			MT.opts.detached = true
		elseif first == "deref" then -- derefs this process handle, requires detach
			local MT = getmetatable(self)
			MT.opts = MT.opts or {}
			MT.opts.deref = true
		elseif first == "windows" then -- hide verbatim hide_console hide_gui
			local winopts = ({ ... })[1]
			if type(winopts) == "table" then
				local MT = getmetatable(self)
				local opts = MT.opts or {}
				MT.opts = opts
				for _, n in ipairs({ "hide", "verbatim", "hide_console", "hide_gui" }) do
					if winopts[n] ~= nil then
						opts[n] = winopts[n]
					end
				end
			end
		elseif first == "cwd" then -- sets cwd for current
			local dir = ({ ... })[1]
			if dir then
				local MT = getmetatable(self)
				MT.opts = MT.opts or {}
				MT.opts.cwd = tostring(dir)
			end
		elseif first == "uid" then -- sets uid for current
			local uid = tonumber(({ ... })[1])
			if uid then
				local MT = getmetatable(self)
				MT.opts = MT.opts or {}
				MT.opts.uid = uid
			end
		elseif first == "gid" then -- sets gid for current
			local gid = tonumber(({ ... })[1])
			if gid then
				local MT = getmetatable(self)
				MT.opts = MT.opts or {}
				MT.opts.gid = gid
			end
		elseif first == "run" then
			-- NOTE: the ones below might have to resolve and do something with context?
			local _ = self[nil]
		elseif first == "clear" then -- clear any cached results, both any final ones placed on the object's metafield, and internal ones, for this object
			error("TODO: implement")
		elseif first == "kill" then -- kill to process handle, with optional signal argument
			error("TODO: implement")
		elseif first == "poll" then -- resolves if unresolved and checks if internal state says done and has the output. might return something, might just return a bool
			error("TODO: implement")
		elseif first == "stdout" then -- resolves and passes raw output pipe without waiting
			error("TODO: implement")
		elseif first == "stderr" then -- raw error pipe without waiting
			error("TODO: implement")
		elseif first == "wait" then -- resolve if unresolved and wait for internal state to say done, might return some kind of result table thing.
			error("TODO: implement")
		elseif first == "output" then -- output as string, implies wait, tostring should do this and trim
			error("TODO: implement")
		elseif first == "error" then -- error as string, implies wait
			error("TODO: implement")
		elseif first == "code" then -- exitcode, implies wait
			error("TODO: implement")
		elseif first == "signal" then -- exit signal, implies wait
			error("TODO: implement")
		end
		return self
	end
end

local function mkOptionPasser(settings, resolve)
	return function(parent_meta, ctx)
		local parent_opts = parent_meta.opts or {}
		local opts = {}
		for k, v in pairs(parent_opts) do
			-- runtime-only state for a single command stays on that command
			if k ~= "env" and k ~= "to_cache" and k ~= "on_exit_hooks" and k ~= "result" then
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
