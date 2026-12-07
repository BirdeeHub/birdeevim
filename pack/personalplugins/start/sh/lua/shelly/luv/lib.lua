return function(uv)
	local M = {}

	--- Waits for a condition to be true or timeout.
	--- Use this specific signature for wait so that our stuff is compatible with neovim
	--- @param timeout integer: maximum time to wait (in ms)
	--- @param callback fun(): boolean function
	--- @param interval? integer: how often to poll (in ms)
	--- @param fast_return? boolean: run check immediately first
	--- @return boolean: true if condition met, false if timed out
	local function wait(timeout, callback, interval, fast_return)
		if fast_return and callback() then
			return true
		end

		interval = interval or 1
		local done = false
		local start = uv.now()
		local timer = uv.new_timer()
		if not timer then
			error("Unable to start uv timer for wait!")
		end

		timer:start(0, interval, function()
			if callback() then
				done = true
				timer:stop()
				timer:close()
			elseif uv.now() - start >= timeout then
				timer:stop()
				timer:close()
			end
		end)

		-- Spin the event loop until done or timeout
		while not done and (uv.now() - start < timeout) do
			uv.run("once")
		end

		if not timer:is_closing() then
			timer:stop()
			timer:close()
		end

		return done
	end

	M.wait = (_G.vim or {}).wait or wait

	---@param handle uv.uv_handle_t?
	function M.close_handle(handle)
		if handle and not handle:is_closing() then
			handle:close()
		end
	end

	--- @param timeout integer
	--- @param cb fun()
	--- @return uv.uv_timer_t
	function M.timer_oneshot(timeout, cb)
	  local timer = assert(uv.new_timer())
	  timer:start(timeout, 0, function()
		timer:stop()
		timer:close()
		cb()
	  end)
	  return timer
	end

	--- @param receiver uv.uv_stream_t
	--- @param data uv.uv_stream_t|string[]|string|fun()|nil
	--- @param on_exit fun(err?)?
	--- @param cache string[]?
	function M.write(receiver, data, on_exit, cache)
		local call_exit = on_exit and on_exit or function() end
		local ty = type(data)
		if ty == "table" then
			local new = {}
			for _, v in ipairs(data) do
				local s = v .. "\n"
				table.insert(new, s)
				if cache then
					table.insert(cache, s)
				end
			end
			local ok, err = receiver:write(new, on_exit)
			if not ok and err then
				call_exit(err)
			end
		elseif ty == "string" then
			if cache then
				table.insert(cache, data)
			end
			local ok, err = receiver:write(data, on_exit)
			if not ok and err then
				call_exit(err)
			end
		elseif ty == "userdata" then
			local finished = false
			local reading_done = false
			local pending = 0
			local read_error

			local function finish(err)
				if finished then
					return
				end
				finished = true
				data:read_stop()
				M.close_handle(data)
				call_exit(err)
			end

			local function check_done()
				if reading_done and pending == 0 then
					finish(read_error)
				end
			end

			local ok, err = data:read_start(function(read_err, chunk)
				if finished or reading_done then
					return
				end

				if chunk then
					pending = pending + 1

					if cache then
						table.insert(cache, chunk)
					end
					local success, write_err = receiver:write(chunk, function(e)
						pending = pending - 1

						if e then
							finish(e)
						else
							check_done()
						end
					end)

					if not success then
						pending = pending - 1
						finish(write_err)
					end
				else
					reading_done = true
					read_error = read_err ~= "EOF" and read_err or nil
					check_done()
				end
			end)

			if not ok then
				reading_done = true
				read_error = err
				check_done()
			end
		elseif ty == "function" then
			local i = 0
			local new
			while true do
				new = data()
				if new == nil then
					if i <= 0 then
						call_exit()
						return
					else
						break
					end
				end
				i = i + 1
				if cache then
					table.insert(cache, new)
				end
				---@diagnostic disable-next-line:param-type-mismatch
				local ok, err = receiver:write(new, function(e)
					i = i - 1
					if new == nil and i <= 0 then
						call_exit(e)
					end
				end)
				if not ok and err then
					new = nil
					i = i - 1
					if i <= 0 then
						call_exit(err)
					end
					return
				end
			end
		elseif data == nil then
			-- Workaround for libuv bug on some versions
			-- to force it to wait until the end
			local ok, err = receiver:write("", function(err)
				if err then
					M.close_handle(receiver)
					call_exit(err)
					return
				end
				local success, error = receiver:shutdown(function(e)
					M.close_handle(receiver)
					call_exit(e)
				end)
				if not success then
					M.close_handle(receiver)
					call_exit(error)
				end
			end)
			if not ok then
				call_exit(err)
			end
		end
	end

	--- @param on_exit fun(err?)?
	--- @param cache string[]?
	--- @param input uv.uv_stream_t
	--- @param out uv.uv_stream_t
	--- @vararg uv.uv_stream_t mirrors
	function M.tee(on_exit, cache, input, out, ...)
		local call_exit = on_exit and on_exit or function() end
		local finished = false
		local reading_done = false
		local pending = 0
		local saved_err
		local outn = select("#", ...) + 1
		local outs = { out, ... }

		local function finish(err)
			if finished then
				return
			end
			finished = true
			input:read_stop()
			M.close_handle(input)
			call_exit(err)
		end

		local function check_done()
			if reading_done and pending == 0 then
				finish(saved_err)
			end
		end

		local ok, err = input:read_start(function(read_err, chunk)
			if finished or reading_done then
				return
			end

			if chunk then

				if cache then
					table.insert(cache, chunk)
				end
				for i = 1, outn do
					local o = outs[i]
					if o then
						pending = pending + 1
						local success, write_err = o:write(chunk, function(e)
							pending = pending - 1
							if e then
								if e and not saved_err then
									saved_err = e
									outs[i] = nil
								end
								check_done()
							else
								check_done()
							end
						end)
						if not success then
							pending = pending - 1
							if not saved_err then
								saved_err = write_err
								outs[i] = nil
							end
							check_done()
						end
					end
				end
			else
				reading_done = true
				saved_err = read_err ~= "EOF" and read_err or saved_err or nil
				check_done()
			end
		end)

		if not ok then
			reading_done = true
			saved_err = err
			check_done()
		end
	end

	--- @param receiver uv.uv_stream_t
	--- @param data (string[]|string|fun()|uv.uv_stream_t)[]
	--- @param close boolean?
	--- @param on_exit fun(err?)?
	--- @param cache string[]?
	function M.write_sequential(receiver, data, close, on_exit, cache)
		local inputs = type(data) == "table" and data or { data }
		local function process_next(i, errormsg)
			if errormsg then
				if close then
					M.write(receiver, nil, function()
						if on_exit then
							on_exit(errormsg)
						end
					end)
				elseif on_exit then
					on_exit(errormsg)
				end
				return
			end
			local input = inputs[i]
			if not input then
				if close then
					M.write(receiver, nil, on_exit)
				elseif on_exit then
					on_exit()
				end
				return
			end
			M.write(receiver, input, function(err)
				process_next(i + 1, err)
			end, cache)
		end
		process_next(1)
	end

	--- uv.spawn will completely overwrite the environment
	--- when we just want to modify the existing one, so
	--- make sure to prepopulate it with the current env.
	--- @param env? table<string,string|number>
	--- @param clear_env? boolean
	--- @return string[]?
	function M.setup_env(env, clear_env)
	  if not clear_env then
		local function extend_tbl(t,n)
		  for k, v in pairs(n) do
			t[k] = v
		  end
		  return t
		end
		--- @type table<string,string|number>
		env = extend_tbl(uv.os_environ(), env or {})
	  end

	  local renv = {} --- @type string[]
	  for k, v in pairs(env or {}) do
		renv[#renv + 1] = string.format('%s=%s', k, tostring(v))
	  end

	  return renv
	end

	return M
end
