local M = {}

local nixInfo = _G.nixInfo or function (default, ...) return default end

function M.write_file(opts, filename, content)
  local file = io.open(filename, opts.append and "a" or "w")
  if not file then return nil end
  file:write(content .. (opts.newline ~= false and "\n" or ""))
  file:close()
  return filename
end
function M.read_file(filename)
  local file = io.open(filename, "r")
  if not file then return nil end
  local content = file:read("*a")
  file:close()
  return content
end
function M.split_string(str, delimiter)
  local result = {}
  for match in (str .. delimiter):gmatch("(.-)" .. delimiter) do
    table.insert(result, match)
  end
  return result
end

---@param cmd string[]
---@param opts? { env?: table<string,string>, stdin?: string|string[]|fun():string? }
---@return { code: integer, stdout: string, stderr: string }
local function bw(cmd, opts)
  opts = opts or {}
  local isfin = type(opts.stdin) == "function"
  local stdin = isfin and true or opts.stdin
  ---@cast stdin string|string[]|true?
  local cmd = vim.system(cmd, {
    text = true,
    env = opts.env,
    stdin = stdin,
  })
  if isfin then
    local towrite = opts.stdin()
    while towrite do
      cmd:write(towrite)
    end
    cmd:write(nil)
  end
  local res = cmd:wait()
  return {
    code = res.code,
    stdout = vim.trim(res.stdout or ""),
    stderr = vim.trim(res.stderr or ""),
  }
end

---@return string? session
---@return boolean ok
function M.authTerminal()
  local function full_logon()
    local email = vim.fn.inputsecret('Enter email: ')
    local pass = vim.fn.inputsecret('Enter password: ')
    local done = false
    local ret = bw({ "bw", "login", "--raw", "--quiet", "--passwordenv", "BWPASS", email }, {
      env = { BWPASS = pass },
      stdin = function()
        if not done then
          done = true
          return vim.fn.inputsecret('New device login code: ')
        end
        return nil
      end,
    })
    return pass, ret.code == 0
  end
  local function unlock(password)
    local ret = bw({ "bw", "unlock", "--raw", "--nointeraction", "--passwordenv", "BWPASS" }, {
      env = { BWPASS = password or vim.fn.inputsecret('Enter password: ') },
    })
    return ret.stdout, ret.code == 0
  end
  local session = os.getenv('BW_SESSION')
  if session then
    return session, true
  else
    local login_check = bw({ "bw", "login", "--check" })
    if login_check.stdout == "You are logged in!" then
      return unlock()
    else
      local pass, ok = full_logon()
      if ok and pass then
        return unlock(pass)
      end
    end
    return session, false
  end
end

---@class birdee.authentry
---@field enable boolean
---@field cache boolean
---@field bw_id string[]
---@field localpath string
---@field action fun(key)

---@param entries table<string, birdee.authentry>
function M.get_auths(entries)
  local to_fetch = {}
  local cached = {}
  for name, entry in pairs(entries) do
    if entry.enable ~= false and entry.bw_id and entry.localpath and vim.fn.filereadable(entry.localpath) == 0 then
      to_fetch[name] = entry
    elseif entry.enable ~= false and entry.localpath and vim.fn.filereadable(entry.localpath) ~= 0 then
      cached[name] = entry
    end
  end
  local final = {}
  if next(to_fetch) ~= nil then
    local session, ok = M.authTerminal()
    if session and ok then
      for name, entry in pairs(to_fetch) do
        local cmd = { "bw", "get", "--nointeraction" }
        vim.list_extend(cmd, entry.bw_id)
        local ret = bw(cmd, { env = { BW_SESSION = session } })
        local key = ret.code == 0 and ret.stdout or nil
        if entry.cache and key then
          local handle = io.open(entry.localpath, "w")
          if handle then
            handle:write(key)
            handle:close()
            vim.loop.fs_chmod(entry.localpath, 384, function(err, success)
              if err then
                print("Failed to set file permissions: " .. err)
              end
            end)
          end
        end
        final[name] = key
      end
    end
  end
  for name, entry in pairs(cached) do
    local handle = io.open(entry.localpath, "r")
    local key
    if handle then
      key = handle:read("*l")
      handle:close()
    end
    final[name] = handle and key or nil
  end
  for name, key in pairs(final) do
    if entries[name].action then
      entries[name].action(key)
    end
  end
end

---@type fun(moduleName: string): any
function M.lazy_require_funcs(moduleName)
  return setmetatable({}, {
    __call = function (_, ...)
        return require(moduleName)(...)
    end,
    __index = function(_, key)
      return function(...)
        local module = require(moduleName)
        return module[key](...)
      end
    end,
  })
end

function M.nix_table()
  local allow_createfn = true
  local createfn
  createfn = function(key)
      return allow_createfn and vim.defaulttable(createfn) or nil
  end
  return setmetatable({}, {
    __index = function(tbl, key)
      if allow_createfn and key == "resolve" then
        return function()
          allow_createfn = false
          return tbl
        end
      end
      rawset(tbl, key, createfn(key))
      return rawget(tbl, key)
    end,
  })
end

function M.lsp_ft_fallback(name)
  local nvimlspcfg = M.get_nix_plugin_path "nvim-lspconfig"
  if not nvimlspcfg then
    local matches = vim.api.nvim_get_runtime_file("pack/*/*/nvim-lspconfig", false)
    nvimlspcfg = assert(matches[1], "nvim-lspconfig not found!")
  end
  vim.api.nvim_create_user_command("LspGetFiletypesToClipboard",function(opts)
    local lspname = assert(opts.fargs[1] or vim.fn.getreg("+") or name, "no name to search for provided or in clipboard")
    local ok, lspcfg = pcall(dofile, nvimlspcfg .. "/lsp/" .. lspname .. ".lua")
    if not ok or not lspcfg then error("failed to get config for lsp: " .. lspname) end
    vim.fn.setreg("+",
      "filetypes = "
      .. vim.inspect(lspcfg.filetypes or {})
      .. ","
    )
  end, { nargs = '?' })
  vim.schedule(function() vim.notify((name or "lsp") .. " not provided filetype", vim.log.levels.WARN) end)
  return name and dofile(nvimlspcfg .. "/lsp/" .. name .. ".lua").filetypes or {}
end

function M.insert_many(dst, ...)
  for i = 1, select('#', ...) do
    local val = select(i, ...)
    if val ~= nil then
      table.insert(dst, val)
    end
  end
  return dst
end

function M.extend_many(dst, ...)
  for i = 1, select('#', ...) do
    local val = select(i, ...)
    if type(val) == 'table' then
      vim.list_extend(dst, val)
    end
  end
  return dst
end

function M.get_nix_plugin_path(name)
  if vim.g.nix_info_plugin_name then
    return nixInfo(nil, "plugins", "lazy", name) or nixInfo(nil, "plugins", "start", name)
  else
    return vim.api.nvim_get_runtime_file("pack/*/*/" .. name, false)[1]
  end
end

M.auto_enable_handler = {
  spec_field = "auto_enable",
  set_lazy = false,
  modify = function(plugin)
    if vim.g.nix_info_plugin_name then
      if type(plugin.auto_enable) == "table" then
        for _, name in pairs(plugin.auto_enable) do
          if not M.get_nix_plugin_path(name) then
            plugin.enabled = false
            break
          end
        end
      elseif type(plugin.auto_enable) == "string" then
        if not M.get_nix_plugin_path(plugin.auto_enable) then
          plugin.enabled = false
        end
      elseif type(plugin.auto_enable) == "boolean" and plugin.auto_enable then
        if not M.get_nix_plugin_path(plugin.name) then
          plugin.enabled = false
        end
      end
    end
    return plugin
  end,
}

M.for_cat_handler = {
  spec_field = "for_cat",
  set_lazy = false,
  modify = function(plugin)
    if vim.g.nix_info_plugin_name then
      if type(plugin.for_cat) == "table" then
        plugin.enabled = nixInfo(plugin.for_cat.default, "settings", "cats", plugin.for_cat.cat)
      elseif type(plugin.for_cat) == "string" then
        plugin.enabled = nixInfo(false, "settings", "cats", plugin.for_cat)
      end
    end
    return plugin
  end,
}

function M.try_get_mod(name, force)
  local mod = package.loaded[name]
  if not force then
    return mod
  end
  if mod == nil then
    local ok
    ok, mod = pcall(require, name)
    if not ok then
      return nil
    end
  end
  return mod
end

local loadstate = function(wk, state)
  if not wk then
    vim.schedule(function() vim.notify("failed to load which-key", vim.log.levels.WARN, { title = "lze wk handler", }) end)
    return
  end
  for _, def in pairs(state.wk_deferred) do
    wk.add(def)
  end
  state.wk_deferred = {}
  state.called = false
end
local wkstate = {
  wk_deferred = {},
  wk_spec = nil,
  called = false,
}
M.wk_handler = {
  spec_field = "wk",
  set_lazy = false,
  add = function(plugin)
    if not plugin.wk then
      return
    end
    if type(plugin.wk) == "string" then
      wkstate.wk_spec = plugin.wk
      return
    end
    local wk = M.try_get_mod "which-key"
    if wk then
      wk.add(plugin.wk)
    else
      table.insert(wkstate.wk_deferred, plugin.wk)
    end
  end,
  -- after all the specs, try again
  post_def = function()
    local wk = M.try_get_mod "which-key"
    if wk then
      loadstate(wk, wkstate)
    elseif wkstate.wk_spec then
      if not wkstate.called then
        local lze = require 'lze'
        if lze.state(wkstate.wk_spec) ~= false then
          wkstate.called = true
          lze.load {
            "WHICH_KEY_ADD_CALLS",
            on_plugin = wkstate.wk_spec,
            allow_again = true,
            lazy = true,
            load = function()
              -- load it after the after function instead of before just in case
              vim.schedule(function()
                loadstate(M.try_get_mod("which-key", true), wkstate)
              end)
            end,
          }
        else
          loadstate(M.try_get_mod("which-key", true), wkstate)
        end
      end
    end
  end,
  -- if the handler is unregistered
  cleanup = function()
    wkstate.wk_deferred = {}
    wkstate.called = false
    wkstate.wk_spec = nil
  end,
}

return M
