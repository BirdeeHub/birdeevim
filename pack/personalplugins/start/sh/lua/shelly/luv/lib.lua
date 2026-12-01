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

	--- @param receiver uv.uv_stream_t
	--- @param data string[]|string|fun()|nil
	--- @param on_exit fun(err?)?
	function M.write(receiver, data, on_exit)
		local call_exit = on_exit and on_exit or function() end
		local ty = type(data)
		if ty == "table" then
			local new = {}
			for _, v in ipairs(data) do
				table.insert(new, v .. "\n")
			end
			local ok, err = receiver:write(new, on_exit)
			if not ok and err then
				call_exit(err)
			end
		elseif ty == "string" then
			local ok, err = receiver:write(data, on_exit)
			if not ok and err then
				call_exit(err)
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

	--- @param receiver uv.uv_stream_t
	--- @param data (string[]|string|fun()|uv.uv_stream_t)[]
	--- @param close boolean?
	--- @param on_exit fun(err?)?
	function M.write_sequential(receiver, data, close, on_exit)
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
			if type(input) == "userdata" then
				---@cast input uv.uv_stream_t
				input:read_start(function(err, d)
					if d then
						local ok, e = receiver:write(d)
						if not ok then
							input:read_stop()
							M.close_handle(input)
							process_next(i + 1, e)
						end
					else
						input:read_stop()
						M.close_handle(input)
						process_next(i + 1, err ~= "EOF" and err or nil)
					end
				end)
			else
				M.write(receiver, input, function(err)
					process_next(i + 1, err)
				end)
			end
		end
		process_next(1)
	end

	return M
end
