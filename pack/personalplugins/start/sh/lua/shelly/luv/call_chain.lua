return function(unpack_, uv, lib)
	if not uv then
		error("shelly.luv backend requires luv (or neovim)")
	end
	-- TODO: this is vibes. Review and improve until it is not vibes. Maybe even rewrite.
	-- Like, this seems to work but I guarantee it is not doing everything as efficiently as possible.

	local function pipe_pair()
		local ok, pair = pcall(uv.pipe, { nonblock = true }, { nonblock = true })
		if not ok or type(pair) ~= "table" or not pair.read or not pair.write then
			error("shelly.luv: uv.pipe(fd_pair) is required for piping\n" .. tostring(pair))
		end
		return pair
	end

	-- Open one end of a pipe pair as a uv pipe handle.
	local function open_pipe(fd)
		local handle = assert(uv.new_pipe(false))
		local ok, err = handle:open(fd)
		if not ok then
			handle:close()
			error("shelly.luv: could not open pipe fd " .. tostring(fd) .. ": " .. tostring(err))
		end
		return handle
	end

	local function close_fd(fd)
		if fd ~= nil then
			pcall(uv.fs_close, fd)
		end
	end

	local function concat_chunks(chunks)
		if not chunks or #chunks == 0 then
			return nil
		end
		return table.concat(chunks)
	end

	local function init_cache(node)
		local cache = node.cache
		cache.outputs = {}
		cache.handles = cache.handles or {}
		cache.raw = nil -- checked in init.lua
		cache.done = false -- checked in init.lua
		cache._started = true -- checked in init.lua
		cache._exited = false
		cache._pending = 0
		cache.result = nil -- checked in init.lua
		cache.code = nil
		cache.signal = nil
		cache._err = nil
		node.meta.result = nil -- checked in init.lua
		return cache
	end

	local function finalize_node(node, err)
		local cache = node.cache
		if not cache then
			return
		end
		if err then
			cache._err = (cache._err and (cache._err .. "\n") or "") .. tostring(err)
		end
		if cache.done or not cache._exited or (cache._pending or 0) > 0 then
			return
		end
		cache.done = cache.timed_out and "timeout" or true
		local outputs = cache.outputs or {}
		local out = concat_chunks(outputs[1])
		local errout = concat_chunks(outputs[2])
		if cache._err then
			errout = (errout and (errout .. "\n") or "") .. cache._err
		end
		cache.output = out
		cache.error = errout
		cache.result = {
			done = cache.done,
			code = cache.code,
			exitcode = cache.code,
			signal = cache.signal,
			output = out,
			stdout = out,
			error = errout,
			stderr = errout,
			outputs = outputs,
		}
		node.meta.result = cache.result
		pcall(node.on_exit, cache.code, cache.signal)
	end

	-- Every stdin source attached to a command (node.stdio[0]).
	-- kind = "nested" | "stream" | "fd" | "data"
	local function stdin_sources(node)
		local sources = {}
		for _, item in ipairs(node.stdio[0] or {}) do
			local t = type(item)
			if t == "userdata" then
				sources[#sources + 1] = { kind = "stream", stream = item }
			elseif t == "table" then
				if item.collected_context then
					sources[#sources + 1] = { kind = "nested", chain = item.collected_context }
				else
					local name = item.name
					if type(name) == "userdata" then
						sources[#sources + 1] = { kind = "stream", stream = name }
					elseif name == 0 then
						local args = item.args or {}
						local resolved_inputs = item.resolved_inputs
						-- `[0](...)` arguments in order.
						-- Resolved command args use pre-collected chains stored on a
						-- side table (not in args) so user values cannot collide.
						for i = 1, (args.n or 0) do
							local chain = resolved_inputs and resolved_inputs[i]
							if chain then
								sources[#sources + 1] = { kind = "nested", chain = chain }
							else
								local arg = args[i]
								if type(arg) == "userdata" then
									sources[#sources + 1] = { kind = "stream", stream = arg }
								elseif type(arg) == "number" then
									sources[#sources + 1] = { kind = "fd", fd = arg }
								elseif arg ~= nil and arg ~= false then
									sources[#sources + 1] = { kind = "data", data = arg }
								end
							end
						end
					end
				end
			end
		end
		return sources
	end

	-- Per fd output plan: action = "pass" | "redirect" | "disabled" | "cache".
	-- A redirected fd with a true second argument is mirrored downstream as well.
	local function output_specs(node)
		local specs = {}
		local explicit = false
		for fd, list in pairs(node.stdio or {}) do
			if fd ~= 0 and type(list) == "table" then
				for _, d in ipairs(list) do
					if type(d) == "userdata" then
						specs[fd] = { action = "redirect", target = d }
						explicit = true
					elseif type(d) == "table" and type(d.name) == "userdata" then
						-- [CHANGE 1] A hanging `[pipe]` directive is a node whose
						-- name is the pipe handle. Handle it here so init.lua does
						-- not need to discard directive structure.
						specs[fd] = { action = "redirect", target = d.name }
						explicit = true
					elseif type(d) == "table" and type(d.name) == "number" then
						local args = d.args or {}
						local n = args.n or 0
						local arg = args[1]
						local tee = n >= 2 and args[2] == true
						if arg == false then
							specs[fd] = { action = "disabled" }
						elseif type(arg) == "number" or type(arg) == "userdata" then
							specs[fd] = { action = "redirect", target = arg, tee_target = tee and arg or nil }
						else
							specs[fd] = { action = "pass" }
						end
						explicit = true
					end
				end
			end
		end

		-- any integer or pipe output
		-- directive (anything except fd 0) means only the named fds are
		-- considered. There is no implicit fd 1 <-> fd 2 fallback.
		if not explicit then
			specs[1] = { action = "pass" }
		end
		-- [CHANGE 3] A cached fd that is not otherwise passed downstream still
		-- needs a reader; otherwise `("cache", 2)` never populates `("error")`.
		local to_cache = (node.meta and node.meta.opts or {}).to_cache or {}
		for fd in pairs(to_cache) do
			if fd ~= 0 and not specs[fd] then
				specs[fd] = { action = "cache" }
			end
		end
		return specs, explicit
	end

	-- `top_level` is the final command the caller resolved directly. Its output is
	-- captured (both stdout and stderr) even when the caller only asked for a
	-- result string later. Nested chains stay lazy and only pass fd 1 by default.
	local function plan_chain(chain, top_level)
		local plans = {}
		for i, node in ipairs(chain) do
			init_cache(node)
			local specs, explicit = output_specs(node)
			local is_last = i == #chain
			if top_level and is_last then
				if not explicit then
					specs[2] = specs[2] or { action = "pass" }
				end
				for fd in pairs(node.cache.raw_want or {}) do
					if not specs[fd] then
						specs[fd] = { action = "pass" }
					end
				end
			end
			local passes = false
			local pass_count = 0
			for _, spec in pairs(specs) do
				if spec.action == "pass" or spec.tee_target then
					passes = true
					pass_count = pass_count + 1
				end
			end
			plans[i] = {
				sources = stdin_sources(node),
				outputs = specs,
				passes = passes,
				pass_count = pass_count,
				is_last = is_last,
				raw = top_level and is_last,
			}
		end
		return plans
	end

	local function needs_stdin_pipe(plan, prev)
		if prev and prev.passes then
			return true
		end
		local n = #plan.sources
		if n == 0 then
			return false
		end
		if n == 1 and (plan.sources[1].kind == "stream" or plan.sources[1].kind == "fd") then
			return false
		end
		return true
	end

	-- iterate along the list, setup/connect stdio, and spawn each command.
	-- intermediate output is only kept when marked with :cache(fd...).
	-- final state is written into each node.cache / node.meta.result.
	---@type fun(context_chain: ({ path: string, opts_no_io: table, on_exit: function, cache: table, meta: table, stdio: table })[], sink: any?)
	local run_chain

	-- Feed the explicit stdin inputs in order. Consecutive plain inputs are handed
	-- to lib.write_sequential; nested command chains are run one at a time.
	local function feed_sources(writer, sources, index, on_done)
		local batch = {}
		local i = index
		while i <= #sources do
			local source = sources[i]
			if source.kind == "nested" then
				break
			end
			local value
			if source.kind == "stream" then
				value = source.stream
			elseif source.kind == "fd" then
				local ok, handle = pcall(open_pipe, source.fd)
				if ok then
					value = handle
				end
			else
				value = source.data
			end
			if value ~= nil then
				batch[#batch + 1] = value
			end
			i = i + 1
		end

		local function next_sources()
			local nested = sources[i]
			if nested and nested.kind == "nested" then
				run_chain(nested.chain, {
					writer = writer,
					close = false,
					on_done = function()
						feed_sources(writer, sources, i + 1, on_done)
					end,
				})
			else
				on_done()
			end
		end

		if #batch > 0 then
			lib.write_sequential(writer, batch, false, next_sources)
		else
			next_sources()
		end
	end

	local function close_stdin(state)
		if state.closed then
			return
		end
		state.closed = true
		lib.write(state.writer, nil)
	end

	-- Called when one previous-command output has finished being forwarded.
	-- Explicit sources are only started after every forwarded stream is done, so
	-- the previous command's output always comes first.
	local function previous_done(state)
		state.prev_pending = state.prev_pending - 1
		if state.prev_pending > 0 then
			return
		end
		if #state.sources > 0 then
			feed_sources(state.writer, state.sources, 1, function()
				close_stdin(state)
			end)
		else
			close_stdin(state)
		end
	end

	local function release_sink(sink, err)
		if not sink then
			return
		end
		sink.pending = (sink.pending or 0) - 1
		if sink.pending > 0 then
			return
		end
		local function done()
			if sink.on_done then
				sink.on_done(err)
			end
		end
		if sink.close and sink.writer then
			lib.write(sink.writer, nil, done)
		else
			done()
		end
	end

	run_chain = function(chain, sink)
		if not chain or #chain == 0 then
			if sink then
				sink.pending = 0
				release_sink(sink)
			end
			return
		end

		local plans = plan_chain(chain, sink == nil)
		local stdin = {}

		for i = 1, #chain do
			local plan = plans[i]
			local prev = i > 1 and plans[i - 1] or nil
			if needs_stdin_pipe(plan, prev) then
				local pair = pipe_pair()
				stdin[i] = {
					read_fd = pair.read,
					writer = open_pipe(pair.write),
					prev_pending = prev and prev.pass_count or 0,
					sources = plan.sources,
					closed = false,
				}
			end
		end

		if sink then
			sink.pending = plans[#plans].pass_count
		end

		local close_after_spawn = {}
		local function defer_close(fd)
			if fd ~= nil then
				close_after_spawn[#close_after_spawn + 1] = fd
			end
		end

		local function add_tee(node, read_h, cache_chunks, outputs, on_exit)
			node.cache._pending = node.cache._pending + 1
			lib.tee(function(tee_err)
				node.cache._pending = node.cache._pending - 1
				finalize_node(node, tee_err)
				on_exit(tee_err)
			end, cache_chunks, read_h, unpack_(outputs))
		end

		for i, node in ipairs(chain) do
			local plan = plans[i]
			local stdio = {}
			local inpipe = stdin[i]

			-- stdin (uv.spawn's stdio table is positional: [1] = child fd 0)
			if inpipe then
				stdio[1] = inpipe.read_fd
				defer_close(inpipe.read_fd)
			elseif #plan.sources == 1 then
				local source = plan.sources[1]
				if source.kind == "stream" then
					stdio[1] = source.stream
				elseif source.kind == "fd" then
					stdio[1] = source.fd
				end
			end

			-- outputs
			for fd, spec in pairs(plan.outputs) do
				local slot = fd + 1
				if spec.action == "redirect" and not spec.tee_target then
					stdio[slot] = spec.target
				elseif spec.action == "cache" then
					-- [CHANGE 3] Capture this fd locally without passing it on.
					local cache_chunks = node.cache.outputs[fd] or {}
					node.cache.outputs[fd] = cache_chunks
					local pair = pipe_pair()
					local read_h = open_pipe(pair.read)
					node.cache.handles[#node.cache.handles + 1] = read_h
					stdio[slot] = pair.write
					defer_close(pair.write)
					add_tee(node, read_h, cache_chunks, {}, function() end)
				elseif spec.action == "pass" or spec.tee_target then
					local raw_want = plan.raw and node.cache.raw_want and node.cache.raw_want[fd] or nil
					local to_cache = (node.meta.opts or {}).to_cache or {}
					local cache_chunks = nil
					if (plan.is_last or to_cache[fd]) and not (raw_want and not raw_want.cache) then
						cache_chunks = node.cache.outputs[fd] or {}
						node.cache.outputs[fd] = cache_chunks
					end

					local pair = pipe_pair()
					local read_h = open_pipe(pair.read)
					node.cache.handles[#node.cache.handles + 1] = read_h
					stdio[slot] = pair.write
					defer_close(pair.write)

					local outputs = {}
					local owned_target
					if spec.tee_target then
						local target = spec.tee_target
						if type(target) == "number" then
							local ok, handle = pcall(open_pipe, target)
							if ok then
								target = handle
								owned_target = handle
							else
								target = nil
							end
						end
						if target then
							outputs[#outputs + 1] = target
						end
					end

					local raw_writer
					if raw_want then
						local raw_pair = pipe_pair()
						local raw_reader = open_pipe(raw_pair.read)
						raw_writer = open_pipe(raw_pair.write)
						node.cache.raw = node.cache.raw or {}
						node.cache.raw[fd] = raw_reader
						outputs[#outputs + 1] = raw_writer
					end

					if plan.is_last then
						if sink then
							outputs[#outputs + 1] = sink.writer
						end
						add_tee(node, read_h, cache_chunks, outputs, function(err)
							lib.close_handle(owned_target)
							lib.close_handle(raw_writer)
							if sink then
								release_sink(sink, err)
							end
						end)
					else
						local downstream = stdin[i + 1]
						outputs[#outputs + 1] = downstream.writer
						add_tee(node, read_h, cache_chunks, outputs, function()
							lib.close_handle(owned_target)
							previous_done(downstream)
						end)
					end
				end
			end

			local meta_opts = (node.meta and node.meta.opts) or {}
			local spawn_opts = {}
			for k, v in pairs(node.opts_no_io or {}) do
				spawn_opts[k] = v
			end
			spawn_opts.stdio = stdio
			spawn_opts.env = lib.setup_env(uv, (node.opts_no_io or {}).env, meta_opts.clean_env)

			local handle, pid_or_err = uv.spawn(node.path, spawn_opts, function(code, signal)
				node.cache._exited = true
				node.cache.code = code
				node.cache.signal = signal
				local t = node.cache.timeout_timer
				if t and not t:is_closing() then
					t:stop()
					t:close()
				end
				if handle and not handle:is_closing() then
					handle:close()
				end
				finalize_node(node)
			end)

			if not handle then
				node.cache._exited = true
				node.cache.code = -1
				node.cache.signal = 0
				finalize_node(node, pid_or_err)
			else
				node.cache.handle = handle
				node.cache.pid = pid_or_err
				if meta_opts.detached and meta_opts.deref and handle.unref then
					handle:unref()
				end
				-- Start a timeout timer that kills the process and
				-- marks completion as "timeout", finalizing with whatever exists.
				local timeout = meta_opts.timeout
				if timeout and timeout > 0 then
					node.cache.timeout_timer = lib.timer_oneshot(uv, timeout, function()
						local cache = node.cache
						if not cache or cache.result or cache.done then
							return
						end
						cache.timed_out = true
						if handle and not handle:is_closing() then
							pcall(handle.kill, handle, "sigkill")
						end
						-- If already exited but output drains are stuck, finalize now.
						if cache._exited then
							cache._pending = 0
							finalize_node(node)
						end
					end)
				end
			end
		end

		for _, fd in ipairs(close_after_spawn) do
			close_fd(fd)
		end

		-- Start stdin feeding for commands that are not waiting on a previous one.
		for i = 1, #chain do
			local state = stdin[i]
			if state and state.prev_pending == 0 then
				if #state.sources > 0 then
					feed_sources(state.writer, state.sources, 1, function()
						close_stdin(state)
					end)
				else
					close_stdin(state)
				end
			end
		end

		if sink and sink.pending == 0 then
			release_sink(sink)
		end
	end

	return run_chain
end
