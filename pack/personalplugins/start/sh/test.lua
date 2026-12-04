#!/usr/bin/env lua
-- LAZY but fine for now, pulling in personal repl lib
require('birdee').openLibs()
package.add_dir("./lua")
local sh = require('shelly').luv()
print(inspect(sh[uv.new_pipe()].seq(1, 10).wc(sh.seq(1, 10), "-l")[uv.new_pipe()][nil]))
