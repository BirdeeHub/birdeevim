#!/usr/bin/env lua
-- LAZY but fine for now, pulling in personal repl lib
require('birdee').openLibs()
package.add_dir("./lua")
local sh = require('shelly').luv()
print(inspect(sh.seq(1, 10)[sh.seq(1, 10)].wc "-l" "run"))
print(inspect(sh.seq(1, 10)[2][sh.seq(1, 10)].wc "-l" "run"))
print(inspect(sh.seq(1, 10)[1][2][sh.seq(1, 10)].wc "-l" "run")) -- same as above? different?
print(inspect(sh.seq(1, 10)[1](false)[2][sh.seq(1, 10)].wc "-l" "run")) -- like, should we require 1 be excluded or does including any directive mean to include only those

print(inspect(sh[uv.new_pipe()].seq(1, 10)[sh.seq(1, 10)].wc "-l" [uv.new_pipe()]"run"))
print(inspect(sh[0]"my stdin string".seq(1, 10)[sh.seq(1, 10)].wc "-l" [uv.new_pipe()]"run"))
print(inspect(sh[0]"my stdin string".seq(1, 10)[1][2][sh.seq(1, 10)].wc "-l" [1](uv.new_pipe(), false)[2]"run"))
print(inspect(sh[0]"my stdin string".seq(1, 10)[1](false)[2][sh.seq(1, 10)].wc "-l" [1](uv.new_pipe())[2]"run"))
print(inspect(sh[0]"my stdin string".seq(1, 10)[2][sh.seq(1, 10)].wc "-l" "run"))
