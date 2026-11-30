return function(uv)
	local M = {}

	--- Waits for a condition to be true or timeout.
	--- Use this specific signature for wait so that our stuff is compatible with neovim
	--- @param timeout integer: maximum time to wait (in ms)
	--- @param callback fun(): boolean function
	--- @param interval? integer: how often to poll (in ms)
	--- @param fast_return? boolean: run check immediately first
	--- @return boolean: true if condition met, false if timed out
	M.wait = (_G.vim or {}).wait or function(timeout, callback, interval, fast_return)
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

	return M
end
