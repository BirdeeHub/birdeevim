#!/usr/bin/env lua
-- LAZY but fine for now, pulling in personal repl lib
require('birdee').openLibs()
package.add_dir("./lua")
local sh = require('shelly').luv()
-- run doesnt wait, but wait isn't implemented yet. Eventually tostring will wait also
print(inspect(sh.seq(1, 10)[sh.seq(1, 10)].wc "-l" [nil])) -- default includes 1
print(inspect(sh.seq(1, 10)[2][sh.seq(1, 10)].wc "-l" [nil])) -- include only 2
print(inspect(sh.seq(1, 10)[1](false)[2][sh.seq(1, 10)].wc "-l" [nil])) -- This one is the same as above
print(inspect(sh.seq(1, 10)[1][2][sh.seq(1, 10)].wc "-l" [nil])) -- This one means include both

print(inspect(sh[uv.new_pipe()].seq(1, 10)[sh.seq(1, 10)].wc "-l" [uv.new_pipe()][nil]))
print(inspect(sh[0]"my stdin string".seq(1, 10)[sh.seq(1, 10)].wc "-l" [uv.new_pipe()][nil]))
print(inspect(sh[0]"my stdin string".seq(1, 10)[1][2][sh.seq(1, 10)].wc "-l" [1](uv.new_pipe(), false)[2][nil]))
print(inspect(sh[0]"my stdin string".seq(1, 10)[1](false)[2][sh.seq(1, 10)].wc "-l" [1](uv.new_pipe())[2][nil]))
print(inspect(sh[0]"my stdin string".seq(1, 10)[2][sh.seq(1, 10)].wc "-l" [nil]))
