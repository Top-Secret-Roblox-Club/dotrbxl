local Fs = require("@std/fs")
local Luau = require("@std/luau")
local Process = require("@lute/process")

local result = Process.run({ "snowluau", "bundle" }, { stdio = "inherit" })
if not result.ok then
	Process.exit(1)
end

local path = "out/dotrbxl.luau"
local bundle = Fs.readFileToString(path)
assert(#bundle > 0, "Empty bundle")
Luau.load(Luau.compile(bundle), path)
assert(#Luau.requires(path) == 0, "Bundle contains external requires")
