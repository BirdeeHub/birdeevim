package.add_dir("./lua")
local sh = require('shelly').luv()
print(inspect(sh[uv.new_pipe()].seq(1, 10).wc(sh.seq(1, 10), "-l")[uv.new_pipe()][nil]))
