#!/usr/bin/env lua
-- LAZY but fine for now, pulling in personal repl lib
require('birdee').openLibs()
package.add_dir("./lua")

local sh = require('shelly').luv()
-- run doesnt wait, but wait isn't implemented yet. Eventually tostring will wait also
print(sh.seq(1, 10).wc "-l") -- default includes 1
print(sh.seq(1, 10)[sh.seq(1, 10)].wc "-l") -- default includes 1
print(sh.seq(1, 10)[2][sh.seq(1, 10)].wc "-l") -- include only 2
print(sh.seq(1, 10)[1](false)[2][sh.seq(1, 10)].wc "-l") -- This one is the same as above
print(sh.seq(1, 10)[1][2][sh.seq(1, 10)][sh.seq(1, 10)].wc "-l") -- This one means include both

print(sh[0]"my stdin string".echo[2][sh.seq(1, 10)].wc "-l" [nil])

local _ = sh.seq(1, 10).wc "-l"[1](1) "wait" -- hook it up to stdout

local res = sh.seq(1, 10).wc "-l"[1](1) "run" -- async

while true do if res "poll" then break end uv.run "once" end
