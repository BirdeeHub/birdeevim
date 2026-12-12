local MP = ...
local base = (MP or "shelly.luv"):gsub("%.init$", "") .. "."
local lib = require(base .. "lib")
local unpack_ = unpack or table.unpack
local get_call_chain_fn = require(base .. "call_chain")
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
---@param ctx { args: table, meta: table, name: string, cache: table, inputs: table[], env_directives: table[], directives: table[], parent: table, from_call: boolean, message: any? }
---@return { path: string, opts_no_io: table, on_exit: function, cache: table, meta: table, stdio: table }
local function fixup_last_command(ctx)
	local opts = ctx.meta.opts or {}
	local exits = opts.on_exit_hooks or {}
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
	local on_exit = function(...)
		for _, f in ipairs(exits) do
			pcall(f, ...)
		end
	end
	return {
		path = ctx.name,
		opts_no_io = opts_no_io,
		stdio = stdio,
		meta = ctx.meta,
		cache = ctx.cache,
		on_exit = on_exit,
	}
end

-- for indexed items other than commands:
-- directives define for the previous command
-- they should be integer keys for fd,
-- if no directive, pass only 1
-- if true or not called then it says "pass this one", so [2] and no [1] means pass only 2, [1][2] means pass both (use same pipe for both)
-- any integer or pipe output directive (anything except fd 0) means only the fds named by those directives are considered; there is no implicit fallback to the other fd
-- if called with false it says don't pass this pipe on.
-- if called with an integer it says use this integer fd from the parent process for this output
-- if called with a pipe it says use this pipe for this output; a second true argument also passes the fd on (tee)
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
				error(
					"env (and also input or fd 0) directives appear before their associated command, unlike other directives, and may not appear last after all other commands"
				)
			end
		elseif ntype == "number" and ctx.name == 0 then
			if last_cmd then
				-- `[0](command)` is the same as `[command]` in input position.
				-- Resolve command arguments into nested stdin
				-- chains, but keep the original args intact and store resolved
				-- chains on a side table so user values cannot collide with an
				-- internal marker.
				local args = ctx.args
				local resolved_inputs = nil
				for i = 1, (args and args.n or 0) do
					local sub = resolve(args[i])
					if sub then
						resolved_inputs = resolved_inputs or {}
						resolved_inputs[i] = collect_context_chain(sub, resolve)
					end
				end
				if resolved_inputs then
					ctx.resolved_inputs = resolved_inputs
				end
				table.insert(last_cmd.inputs, 1, ctx)
			else
				error(
					"input or fd 0 (as well as env) directives appear before their associated command, unlike other directives, and may not appear last after all other commands"
				)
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
		error(
			"all directives other than env and input (fd 0) directives appear after their associated command and may not appear first before all other commands"
		)
	end
	return nodes
end

-- Actions can be called on a directive node (for example `wc("-l")[1](1)("wait")`).
-- A directive is a parent of the command it modifies,
-- and the option passer passes the last command as message down the chain
local function command_context_from_context(ctx)
	if ctx then
		if ctx.message then
			return ctx.message
		elseif type(ctx.name) == "string" then
			return ctx
		end
	end
end

local function command_context(resolve, self)
	return command_context_from_context(resolve(self))
end

local function command_cache(resolve, self)
	local ctx = command_context(resolve, self)
	return ctx and ctx.cache or nil
end

local function command_opts(resolve, self)
	local ctx = command_context(resolve, self)
	local MT = (ctx or {}).meta or getmetatable(self)
	local opts = MT.opts
	if type(opts) ~= "table" then
		opts = {}
		MT.opts = opts
	end
	return opts
end

local function wait_result(uv, resolve, self)
	if not uv then
		error("shelly.luv backend requires luv (or neovim)")
	end
	local _ = self[nil]
	local cache = command_cache(resolve, self)
	if cache and not cache.done then
		lib.make_wait(uv)(MAX_TIMEOUT, function()
			return cache.done and true or nil
		end, 1, true)
	end
	return cache and cache.result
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
			local opts = command_opts(resolve, self)
			if opts then
				local env = opts.env or {}
				for k, v in pairs(first) do
					env[k] = v
				end
				opts.env = env
			end
		elseif first == "cache" then -- whether to cache and reuse stdout and stderr in a chain for the next command or reading via one of the below commands
			local argn = select("#", ...)
			local opts = command_opts(resolve, self)
			if opts then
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
			end
		elseif first == "on_exit" then -- takes 1 arg, same as the function type directive
			local fn = ({ ... })[1]
			local opts = command_opts(resolve, self)
			if opts and type(fn) == "function" then
				local exits = opts.on_exit_hooks or {}
				table.insert(exits, fn)
				opts.on_exit_hooks = exits
			end
		elseif first == "clean_env" then -- don't inherit the env from process for this process
			local opts = command_opts(resolve, self)
			if opts then
				opts.clean_env = true
			end
		elseif first == "detach" then -- sets detached for spawn
			local opts = command_opts(resolve, self)
			if opts then
				opts.detached = true
			end
		elseif first == "deref" then -- derefs this process handle, requires detach
			local opts = command_opts(resolve, self)
			if opts then
				if not opts.detached then
					error(
						"deref not valid without opts.detached! (or the detach argument which is usually used to set it)"
					)
				end
				opts.deref = true
			end
		elseif first == "windows" then -- hide verbatim hide_console hide_gui
			local winopts = ({ ... })[1]
			local opts = command_opts(resolve, self)
			if opts and type(winopts) == "table" then
				for _, n in ipairs({ "hide", "verbatim", "hide_console", "hide_gui" }) do
					if winopts[n] ~= nil then
						opts[n] = winopts[n]
					end
				end
			end
		elseif first == "cwd" then -- sets cwd for current
			local dir = ({ ... })[1]
			local opts = command_opts(resolve, self)
			if opts and dir then
				opts.cwd = tostring(dir)
			end
		elseif first == "uid" then -- sets uid for current
			local uid = tonumber(({ ... })[1])
			local opts = command_opts(resolve, self)
			if opts and uid then
				opts.uid = uid
			end
		elseif first == "gid" then -- sets gid for current
			local gid = tonumber(({ ... })[1])
			local opts = command_opts(resolve, self)
			if opts and gid then
				opts.gid = gid
			end
		elseif first == "timeout" then -- sets timeout for current
			local timeout = tonumber(({ ... })[1])
			local opts = command_opts(resolve, self)
			if opts and timeout then
				opts.timeout = timeout
			end
		elseif first == "run" then
			local _ = self[nil]
			return self
		elseif first == "clear" then -- clear any cached results, both any final ones placed on the object's metafield, and internal ones, for this object
			local ctx = command_context(resolve, self)
			if not ctx then
				return self
			end
			local cache = ctx.cache
			-- TODO:
			-- local all = ({ ... })[1]
			-- if all then clear all in chain instead
			if cache then
				cache.result = nil
				cache.output = nil
				cache.error = nil
				cache.code = nil
				cache.signal = nil
				cache.outputs = {}
				cache._err = nil
				cache.done = false
				-- a finished command may be run again after clearing it
				if cache._exited then
					cache._started = nil
					cache._exited = false
					cache.handle = nil
					cache.pid = nil
				end
			end
			local MT = ctx.meta
			if MT then
				MT.result = nil
			end
			return self
		elseif first == "kill" then -- kill the process handle, with optional signal argument
			-- TODO: this is flawed? At the very least we also need a killall?
			local _ = self[nil]
			local cache = command_cache(resolve, self)
			local sig = ({ ... })[1]
			if type(sig) == "string" then
				sig = SIG[sig:upper()] or SIG.TERM
			elseif type(sig) ~= "number" then
				sig = SIG.TERM
			end
			if cache and cache.handle and not cache.handle:is_closing() then
				pcall(cache.handle.kill, cache.handle, sig)
			end
			return self
		elseif first == "poll" then -- non-blocking progress check
			local _ = self[nil]
			local cache = command_cache(resolve, self)
			local done = cache and cache.done or false
			return done, done and cache.result or nil
		elseif first == "stdout" or first == "stderr" then
			-- TODO: figure out how this raw and raw_want is working
			-- and make sure it is working how you want
			local fd = first == "stdout" and 1 or 2
			local cache_it = ({ ... })[1] == true
			local cache = command_cache(resolve, self)
			if not cache then
				return nil
			end
			cache.raw = cache.raw or {}
			if not cache.raw[fd] then
				cache.raw_want = cache.raw_want or {}
				cache.raw_want[fd] = { cache = cache_it }
				local _ = self[nil]
			end
			if cache.raw[fd] then
				return cache.raw[fd]
			end
			return nil
		elseif first == "wait" then -- resolve if needed and wait for the result
			return wait_result(settings.uv, resolve, self)
		elseif first == "output" then -- output as string, implies wait
			local result = wait_result(settings.uv, resolve, self)
			return result and result.output or nil
		elseif first == "error" then -- error as string, implies wait
			local result = wait_result(settings.uv, resolve, self)
			return result and result.error or nil
		elseif first == "code" then -- exitcode, implies wait
			local result = wait_result(settings.uv, resolve, self)
			return result and (result.exitcode or result.code) or nil
		elseif first == "signal" then -- exit signal, implies wait
			local result = wait_result(settings.uv, resolve, self)
			return result and result.signal or nil
		end
		return self
	end
end

local function mkOptionPasser(resolve)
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
		return { opts = opts }, type(ctx.name) ~= "string" and (ctx.message or resolve(ctx.parent)) or nil
	end
end

local function detect_uv()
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
	return uv
end

local function root__call(self, first, ...)
	local n = select("#", ...)
	local ftype = type(first)
	if n == 0 then
		if ftype == "nil" then
			local MT = getmetatable(self)
			MT.uv = MT.uv or detect_uv()
			return self[nil]
		elseif ftype == "table" then
			getmetatable(self).uv = first
		end
	end
	return self
end

local function mkCommandTostring(settings, resolve)
	return function(self)
		local mt = getmetatable(self)
		local result = mt and mt.result
		if not result then
			local ctx = resolve(self)
			if ctx then
				result = wait_result(settings.uv, resolve, self)
			end
		end
		return trim(tostring(result and result.output or ""))
	end
end

local function mkResolver(settings)
	return function(self, resolve)
		local ctx = resolve(self)
		if not ctx then
			-- The only way for this to trigger is by stealing the metatable with debug.getmetatable and putting it on something else
			error(
				"Shelly luv backend tried to resolve something which is not of its class! This library does not support transferring the metatable to other objects."
			)
		end
		-- resolving the same command twice must not spawn it twice
		local cmd = command_context_from_context(ctx)
		if not (cmd and cmd.cache and cmd.cache._started) then
			local call_chain = get_call_chain_fn(unpack_, settings.uv, lib)
			call_chain(collect_context_chain(ctx, resolve))
		end
		return self
	end
end

local SECRET, REPLY = {}, {}
return require("piper")(function(new, ro, parent)
	local new_mt = getmetatable(new)
	local parent_mt = getmetatable(parent)
	new_mt.uv = parent_mt.uv

	new_mt.decorators = {}
	for k, v in pairs(parent_mt.decorators or {}) do
		new_mt.decorators[k] = v
	end

	new_mt.opts = {}

	ro.set_secrets(SECRET, REPLY)
	ro.set_resolver(mkResolver(new_mt))
	ro.set_option_passer(mkOptionPasser(ro.resolve))
	ro.set_special_call_action(mkSpecialCallAction(new_mt, ro.resolve))
	ro.set_meta("__newindex", ro.newindex("opts"))
	ro.set_child_meta("__newindex", ro.newindex("opts"))
	ro.set_child_meta("__tostring", mkCommandTostring(new_mt, ro.resolve))
	ro.set_child_meta("__concat", function(a, b)
		return tostring(a) .. tostring(b)
	end)
	ro.set_meta("__call", root__call)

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
