--!optimize 2
local ReflectionService = game:GetService("ReflectionService")
local EncodingService = game:GetService("EncodingService")
local buildPlace = require("@self/build-place")

type Field = { name: string, engine: string?, get: ((any, string) -> any)? }
type Group = { class: string, service: boolean, objects: { Instance }, fields: { [string]: Field } }

local SOURCE_WORKERS = 128

local SERVICES = {
	"Workspace", "Lighting", "MaterialService", "ReplicatedFirst", "ReplicatedStorage", "ServerScriptService",
	"ServerStorage", "StarterGui", "StarterPack", "StarterPlayer", "Teams", "SoundService", "TextChatService",
	"LocalizationService",
}

-- Some public properties are saved through a differently named, non-scriptable field.
local ALIASES: { [string]: { [string]: string } } = {
	BasePart = { Color = "Color3uint8", Size = "size", MaterialVariant = "MaterialVariantSerialized" },
	TriangleMeshPart = { MeshSize = "InitialSize" },
	Part = { Shape = "shape" },
	WeldConstraint = { Part0 = "Part0Internal", Part1 = "Part1Internal" },
	Model = { WorldPivot = "WorldPivotData" },
	Fire = { Heat = "heat_xml", Size = "size_xml" },
	Smoke = { Opacity = "opacity_xml", RiseVelocity = "riseVelocity_xml", Size = "size_xml" },
	Sound = { RollOffMaxDistance = "xmlRead_MaxDistance_3", RollOffMinDistance = "EmitterSize" },
	Instance = { Sandboxed = "DefinesCapabilities" },
}

local function tags(object: Instance)
	local list = object:GetTags()
	return if #list > 0 then table.concat(list, "\0") else nil
end

local function attributes(object: Instance)
	local values = object:GetAttributes()
	return if next(values) then values else nil
end

local function isScript(class: string)
	return class == "Script" or class == "LocalScript" or class == "ModuleScript"
end

local function worldPivot(model: Model)
	-- A childless copy keeps an explicit pivot but loses the computed bounds center.
	local copy = Instance.fromExisting(model) :: Model
	local pivot: CFrame? = copy.WorldPivot
	if pivot == CFrame.identity then
		-- An explicit identity pivot stays fixed when the bounds move.
		local part = Instance.new("Part")
		part.Position = Vector3.yAxis
		part.Parent = copy
		if copy.WorldPivot ~= pivot then pivot = nil end
	end
	copy:Destroy()
	return pivot
end

local function weldState(weld: WeldConstraint)
	-- An enabled weld can still be waiting for its parts to become active.
	if not weld.Enabled then return 0 end
	return if weld.Active then 3 else 1
end

local function weldOffset(weld: WeldConstraint)
	if not weld.Active then return nil end
	local a, b = weld.Part0, weld.Part1
	return if a and b then a.CFrame:ToObjectSpace(b.CFrame) else nil
end

local function schema(class: string, report: (string) -> ())
	local fields: { [string]: Field } = {}
	local ok, members = pcall(function()
		return ReflectionService:GetPropertiesOfClass(class)
	end)
	if ok and members then
		for _, field in members do
			local name: string = field.Name
			local aliases = ALIASES[field.Owner]
			local alias = aliases and aliases[name]
			if name == "Parent" or name == "Archivable" or (field.Permits and not field.Permits.Read) then
				continue
			end
			-- A storage field must not replace its public getter if it appears later.
			local deprecated = field.Display and field.Display.DeprecationMessage
			if alias or (field.Serialized and not deprecated and not fields[name]) then
				local engine: string? = field.Type and field.Type.EngineType
				fields[alias or name] = { name = name, engine = engine }
			end
		end
	else
		report(class .. ": " .. tostring(members or "No reflected properties"))
	end

	fields.Name = { name = "Name" }
	fields.Tags = { name = "Tags", get = tags }
	fields.AttributesSerialize = { name = "Attributes", get = attributes }
	if isScript(class) then
		fields.Source = { name = "Source" }
	elseif class == "WeldConstraint" then
		fields.State = { name = "Enabled", engine = "int", get = weldState }
		fields.CFrame0 = { name = "CFrame0", get = weldOffset }
	elseif fields.WorldPivotData then
		if class ~= "Workspace" then
			fields.WorldPivotData.get = worldPivot
			fields.NeedsPivotMigration = { name = "NeedsPivotMigration", get = function() return false end }
		end
		fields.ScaleFactor = { name = "Scale", get = function(object) return object:GetScale() end }
	end
	-- Legacy setters can snap a part to a palette color or rebuild its rotation from angles.
	if fields.Color3uint8 then
		fields.BrickColor, fields.brickColor = nil, nil
	end
	if fields.size and fields.CFrame then
		fields.Position, fields.Orientation, fields.Rotation = nil, nil, nil
	end
	return fields
end

local function read(object, name)
	return object[name]
end

local function describe(object: Instance)
	local ok, name = pcall(function()
		return object:GetFullName()
	end)
	return if ok then name else tostring(object)
end

local function readSources(group: Group, values, report, progress)
	local count = #group.objects
	local large = count >= 128
	local startTime = os.clock()
	local started, completed, failed, missing = 0, 0, 0, 0
	local waiting: thread?
	local failures = {}
	local function worker()
		while started < count do
			-- Claim the slot before the getter yields. Results can arrive out of order.
			started += 1
			local i = started
			local ok, value = pcall(decompile, group.objects[i])
			if ok and type(value) == "string" then
				values[i] = value
			elseif not ok and group.class == "Script" and tostring(value):lower():match("the script has no code%.?$") then
				values[i] = ""
				missing += 1
			else
				values[i] = false
				failed += 1
				failures[i] = if ok then "Unavailable" else value
			end
			completed += 1
			if completed == count then
				if waiting then task.defer(waiting) end
			elseif not large or completed % 32 == 0 then
				progress(group, "Source", completed)
			end
		end
	end

	for _ = 1, math.min(SOURCE_WORKERS, count) do
		if started == count then break end
		task.spawn(worker)
	end
	if completed < count then
		waiting = coroutine.running()
		coroutine.yield()
	end

	if large then
		local elapsed = math.round((os.clock() - startTime) * 1000)
		print(`[dotrbxl] {group.class}.Source {completed}/{count} in {elapsed} ms ({failed} failed)`)
	end
	if missing > 0 then
		print(`[dotrbxl] Using empty Source for {missing}/{count} scripts where decompile reported no code`)
	end
	if failed > 0 then
		for i, object in group.objects do
			if not values[i] then
				report(describe(object) .. ".Source: " .. tostring(failures[i]))
			end
		end
	end
	return if failed < count then "string" else nil
end

local function readProperties(group: Group, emit, report, progress)
	-- emit consumes the entire column synchronously. Overwrite every slot before reusing it.
	local count = #group.objects
	local values: { any } = table.create(count)
	for savedName, field in group.fields do
		local kind
		if savedName == "Source" and isScript(group.class) then
			kind = readSources(group, values, report, progress)
		else
			local get, name = field.get or read, field.name
			local sample
			for i, object in group.objects do
				local ok, value = pcall(get, object, name)
				if not ok then
					report(describe(object) .. "." .. name .. ": " .. tostring(value))
					value = nil
				elseif value ~= nil then
					sample = value
				end
				values[i] = value or false
			end
			kind = if sample ~= nil then typeof(sample) else nil
		end
		if kind then
			emit(savedName, field.engine, kind, values)
		end
		progress(group, savedName, count)
	end
end

local function inspect(object: Instance)
	if object.Archivable then
		return object.ClassName, object:GetChildren()
	end
	return nil, nil
end

local function collect(report: (string) -> ())
	local byClass: { [string]: Group } = {}
	local groups: { Group } = {}
	local scripts: { Group } = {}
	local refs: { [Instance]: number } = {}
	local parents: { Instance } = {}
	local function add(object: Instance, parent: Instance)
		local ok, class, children = pcall(inspect, object)
		if not ok then
			report(describe(object) .. ": " .. tostring(class))
			return
		elseif not class then
			return
		end
		local group = byClass[class]
		if not group then
			group = { class = class, service = parent == game, objects = {}, fields = schema(class, report) }
			byClass[class] = group
			-- Read the scene before any script source getter can yield between moving parts.
			table.insert(if isScript(class) then scripts else groups, group)
		end
		table.insert(group.objects, object)
		for _, child in children do
			add(child, object)
		end
		-- Number instances in PRNT order, with descendants before their parent.
		refs[object] = #parents
		table.insert(parents, parent)
	end

	for _, class in SERVICES do
		local ok, service = pcall(function()
			return game:FindService(class)
		end)
		if not ok then
			report(class .. ": " .. tostring(service))
		elseif service then
			add(service, game)
		end
	end
	table.move(scripts, 1, #scripts, #groups + 1, groups)
	assert(#groups > 0, "No accessible place services")

	local terrain = byClass.Terrain
	if terrain then
		local ok, cells = pcall(function()
			return (terrain.objects[1] :: Terrain):CountCells()
		end)
		if not ok then
			report("Terrain: " .. tostring(cells))
		elseif cells > 0 then
			report("Terrain: voxel data is not exposed by ReflectionService")
		end
	end
	return groups, refs, parents
end

local function compress(data)
	return EncodingService:CompressBuffer(data, Enum.CompressionAlgorithm.Zstd, 1)
end

local function snapshot()
	local warnings: { string } = {}
	local function report(message: string)
		table.insert(warnings, message)
	end
	print("[dotrbxl] Collecting instances...")
	local groups, refs, parents = collect(report)
	local total = 0
	for _, group in groups do
		for _ in group.fields do
			total += #group.objects
		end
	end
	print(`[dotrbxl] {#parents} instances, {#groups} classes, {total} properties`)

	local done, lastPercent, lastTime = 0, 0, os.clock()
	local function progress(group: Group, name: string, index: number)
		local current = done + index
		local percent = math.floor(100 * current / total)
		local now = os.clock()
		if percent == 100 or percent >= lastPercent + 20 or now - lastTime >= 2 then
			print(`[dotrbxl] Properties {percent}% ({current}/{total}) - {group.class}.{name} {index}/{#group.objects}`)
			lastPercent, lastTime = percent, now
		end
		if index == #group.objects then
			done = current
		end
	end
	local function write(group, emit)
		readProperties(group, emit, report, progress)
	end
	return buildPlace(groups, refs, parents, write, report, compress), warnings
end

-- Concurrent callers share one in-flight snapshot. Never cache bytes across edits.
local callers: { thread } = {}
local function serialize(): (string, { string })
	table.insert(callers, coroutine.running())
	if #callers == 1 then
		task.defer(function()
			local ok, result, warnings = pcall(snapshot)
			local waiting = callers
			callers = {}
			for _, thread in waiting do
				if coroutine.status(thread) == "suspended" then
					task.defer(thread, ok, result, warnings)
				end
			end
		end)
	end
	local ok, result, warnings = coroutine.yield()
	if not ok then
		error(result, 2)
	end
	return result, table.clone(warnings)
end

local function save(name: string?)
	local path = name or `{game.PlaceId}-{game.PlaceVersion}.rbxl`
	local data, warnings = serialize()
	print(`[dotrbxl] Writing {path} ({#data} bytes)...`)
	local ok, reason = writefile(path, data)
	if ok == false or (ok == nil and reason) then
		error(reason or `Failed to write {path}`, 2)
	end
	print(`[dotrbxl] Saved {path} ({#warnings} warnings)`)
	for i = 1, math.min(3, #warnings) do
		warn(`[dotrbxl] {warnings[i]}`)
	end
	return warnings
end

return {
	serialize = serialize,
	save = save
}
