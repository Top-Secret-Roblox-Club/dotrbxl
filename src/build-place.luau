--!optimize 2
local MAGIC = "<roblox!\x89\xff\r\n\x1a\n\0\0"
local COMPRESSION_THRESHOLD = 4096

type Values = { any }
type Refs = { [any]: number }
type Group = { class: string, service: boolean, objects: Values }
type Report = (string) -> ()
type Emit = (string, string?, string, Values) -> ()
type Codec = (buffer) -> buffer
type Writer = { data: buffer, size: number }

-- Keep offsets, not buffer references, across writes that may grow the file.
local function reserve(out: Writer, length: number)
	local pos = out.size
	local size = pos + length
	local capacity = buffer.len(out.data)
	if size > capacity then
		repeat
			capacity *= 2
		until capacity >= size
		local data = buffer.create(capacity)
		buffer.copy(data, 0, out.data, 0, pos)
		out.data = data
	end
	out.size = size
	return out.data, pos
end

local function scalar(width: number, write: (buffer, number, number) -> ())
	return function(out: Writer, value: number)
		local data, pos = reserve(out, width)
		write(data, pos, value)
	end
end

local u8 = scalar(1, buffer.writeu8)
local u16 = scalar(2, buffer.writeu16)
local u32 = scalar(4, buffer.writeu32)
local i32 = scalar(4, buffer.writei32)
local f64 = scalar(8, buffer.writef64)

local function rawFloats(out: Writer, ...: number)
	local count = select("#", ...)
	local data, pos = reserve(out, count * 4)
	for i = 1, count do
		buffer.writef32(data, pos, (select(i, ...)))
		pos += 4
	end
end

local function writeString(data: buffer, pos: number, value: string)
	buffer.writeu32(data, pos, #value)
	buffer.writestring(data, pos + 4, value)
end

local function packedString(out: Writer, value: string)
	local data, pos = reserve(out, 4 + #value)
	writeString(data, pos, value)
end

local function stringSize(values: Values)
	local size = 4 * #values
	for _, v in values do
		size += if v then #v else 0
	end
	return size
end

local function strings(out: Writer, values: Values, size: number?)
	local data, pos = reserve(out, size or stringSize(values))
	for _, v in values do
		local value = v or ""
		writeString(data, pos, value)
		pos += 4 + #value
	end
end

local function zigzag(n: number)
	return if n < 0 then -2 * n - 1 else 2 * n
end

-- Each byte of a big-endian word occupies its own plane across the class.
local function writeWord(data: buffer, pos: number, count: number, n: number)
	buffer.writeu8(data, pos, bit32.rshift(n, 24))
	buffer.writeu8(data, pos + count, bit32.rshift(n, 16))
	buffer.writeu8(data, pos + 2 * count, bit32.rshift(n, 8))
	buffer.writeu8(data, pos + 3 * count, n)
end

local function words(out: Writer, values: Values, encode: (any) -> number)
	local count = #values
	local data, pos = reserve(out, 4 * count)
	for _, value in values do
		writeWord(data, pos, count, encode(value))
		pos += 1
	end
end

local function referents(out: Writer, objects: Values, refs: Refs)
	local previous = 0
	words(out, objects, function(object)
		local id = refs[object] or -1
		local change = id - previous
		previous = id
		return zigzag(change)
	end)
end

local function floatWord(bits: buffer, value: number)
	buffer.writef32(bits, 0, value)
	return bit32.lrotate(buffer.readu32(bits, 0), 1)
end

local function floats(out: Writer, values: Values, key: string?, component: string?)
	local bits = buffer.create(4)
	local count = #values
	local data, pos = reserve(out, 4 * count)
	for _, value in values do
		if value and key then
			value = value[key]
		end
		if value and component then
			value = value[component]
		end
		writeWord(data, pos, count, floatWord(bits, value or 0))
		pos += 1
	end
end

-- Vector3 and CFrame positions share three consecutive coordinate columns.
local function vectors(out: Writer, values: Values)
	local bits = buffer.create(4)
	local count = #values
	local data, pos = reserve(out, 12 * count)
	for _, v in values do
		writeWord(data, pos, count, floatWord(bits, v and v.X or 0))
		writeWord(data, pos + 4 * count, count, floatWord(bits, v and v.Y or 0))
		writeWord(data, pos + 8 * count, count, floatWord(bits, v and v.Z or 0))
		pos += 1
	end
end

local function booleans(out: Writer, values: Values)
	local data, pos = reserve(out, #values)
	for i, value in values do
		buffer.writeu8(data, pos + i - 1, if value then 1 else 0)
	end
end

local function colorByte(value: number)
	return math.clamp(math.round(value * 255), 0, 255)
end

local function rotation(out: Writer, value: any)
	if not value then
		u8(out, 2)
		return
	end
	local _, _, _, a, b, c, d, e, f, g, h, i = value:GetComponents()
	if a == 1 and e == 1 and i == 1 and b == 0 and c == 0 and d == 0 and f == 0 and g == 0 and h == 0 then
		u8(out, 2)
	else
		u8(out, 0)
		rawFloats(out, a, b, c, d, e, f, g, h, i)
	end
end

local function sequence(out: Writer, value: any, attribute: boolean)
	local points = value.Keypoints
	u32(out, #points)
	for _, point in points do
		local time, v = point.Time, point.Value
		if type(v) == "number" then
			if attribute then
				rawFloats(out, point.Envelope, time, v)
			else
				rawFloats(out, time, v, point.Envelope)
			end
		elseif attribute then
			rawFloats(out, 0, time, v.R, v.G, v.B)
		else
			rawFloats(out, time, v.R, v.G, v.B, 0)
		end
	end
end

-- AttributesSerialize uses a separate set of type IDs and little-endian scalars.
local ATTRIBUTE_TYPES = {
	string = 0x02, boolean = 0x03, number = 0x06, UDim = 0x09, UDim2 = 0x0a, BrickColor = 0x0e,
	Color3 = 0x0f, Vector2 = 0x10, Vector3 = 0x11, CFrame = 0x14, EnumItem = 0x15,
	NumberSequence = 0x17, ColorSequence = 0x19, NumberRange = 0x1b, Rect = 0x1c, Font = 0x21,
}

local function attribute(out: Writer, name: string, v: any)
	local kind = typeof(v)
	local id = ATTRIBUTE_TYPES[kind]
	if not id then
		error("unsupported attribute " .. kind, 0)
	end
	packedString(out, name)
	u8(out, id)
	if kind == "string" then
		packedString(out, v)
	elseif kind == "boolean" then
		u8(out, if v then 1 else 0)
	elseif kind == "number" then
		f64(out, v)
	elseif kind == "UDim" then
		rawFloats(out, v.Scale)
		i32(out, v.Offset)
	elseif kind == "UDim2" then
		rawFloats(out, v.X.Scale)
		i32(out, v.X.Offset)
		rawFloats(out, v.Y.Scale)
		i32(out, v.Y.Offset)
	elseif kind == "BrickColor" then
		u32(out, v.Number)
	elseif kind == "Color3" then
		rawFloats(out, v.R, v.G, v.B)
	elseif kind == "Vector2" then
		rawFloats(out, v.X, v.Y)
	elseif kind == "Vector3" or kind == "CFrame" then
		rawFloats(out, v.X, v.Y, v.Z)
		if kind == "CFrame" then
			rotation(out, v)
		end
	elseif kind == "EnumItem" then
		packedString(out, tostring(v.EnumType))
		u32(out, v.Value)
	elseif kind == "NumberSequence" or kind == "ColorSequence" then
		sequence(out, v, true)
	elseif kind == "NumberRange" then
		rawFloats(out, v.Min, v.Max)
	elseif kind == "Rect" then
		rawFloats(out, v.Min.X, v.Min.Y, v.Max.X, v.Max.Y)
	elseif kind == "Font" then
		u16(out, v.Weight.Value)
		u8(out, v.Style.Value)
		packedString(out, v.Family)
		u32(out, 0)
	end
end

local function attributes(out: Writer, values, report: Report)
	if not values then
		u32(out, 0)
		return
	end
	local _, header = reserve(out, 8)
	local count = 0
	for name, value in values do
		local start = out.size
		local ok, err = pcall(attribute, out, name, value)
		if ok then
			count += 1
		else
			out.size = start
			report(name .. ": " .. tostring(err))
		end
	end
	buffer.writeu32(out.data, header, out.size - header - 4)
	buffer.writeu32(out.data, header + 4, count)
end

local function content(out: Writer, values: Values, refs: Refs)
	local uris, objects = {}, {}
	words(out, values, function(value)
		if value and value.Uri then
			table.insert(uris, value.Uri)
			return zigzag(1)
		elseif value and value.Object then
			table.insert(objects, value.Object)
			return zigzag(2)
		end
		return 0
	end)
	u32(out, #uris)
	strings(out, uris)
	u32(out, #objects)
	referents(out, objects, refs)
	u32(out, 0)
end

local function numbers(out: Writer, engine: string?, values: Values)
	local kind = string.lower(engine or "float")
	if kind == "int" or kind == "int32" then
		u8(out, 0x03)
		words(out, values, function(v) return zigzag(v or 0) end)
	elseif kind == "int64" then
		u8(out, 0x1b)
		words(out, values, function(v) return math.floor(zigzag(v or 0) / 2^32) end)
		words(out, values, function(v) return zigzag(v or 0) % 2^32 end)
	elseif kind == "double" or kind == "float64" then
		u8(out, 0x05)
		local data, pos = reserve(out, #values * 8)
		for i, v in values do
			buffer.writef64(data, pos + (i - 1) * 8, v or 0)
		end
	else
		u8(out, 0x04)
		floats(out, values)
	end
end

local function property(out: Writer, classId: number, name: string, engine: string?, kind: string, values: Values, refs: Refs, report: Report)
	local packed, size
	if kind == "string" then
		size = stringSize(values)
		local length = 4 + 4 + #name + 1 + size
		if length >= COMPRESSION_THRESHOLD then
			-- Pack large strings directly into the compression input, including the PROP prefix.
			packed = buffer.create(length)
			out = { data = packed, size = 0 }
		end
	end
	u32(out, classId)
	packedString(out, name)
	if name == "AttributesSerialize" then
		u8(out, 0x01)
		for _, v in values do
			attributes(out, v, report)
		end
	elseif kind == "string" then
		u8(out, 0x01)
		strings(out, values, size)
	elseif kind == "boolean" then
		u8(out, 0x02)
		booleans(out, values)
	elseif kind == "number" then
		numbers(out, engine, values)
	elseif kind == "UDim" then
		u8(out, 0x06)
		floats(out, values, "Scale")
		words(out, values, function(v) return zigzag(v and v.Offset or 0) end)
	elseif kind == "UDim2" then
		u8(out, 0x07)
		floats(out, values, "X", "Scale")
		floats(out, values, "Y", "Scale")
		words(out, values, function(v) return zigzag(v and v.X.Offset or 0) end)
		words(out, values, function(v) return zigzag(v and v.Y.Offset or 0) end)
	elseif kind == "Ray" then
		u8(out, 0x08)
		for _, v in values do
			if v then
				local o, d = v.Origin, v.Direction
				rawFloats(out, o.X, o.Y, o.Z, d.X, d.Y, d.Z)
			else
				rawFloats(out, 0, 0, 0, 0, 0, 0)
			end
		end
	elseif kind == "Faces" or kind == "Axes" then
		local keys = if kind == "Faces" then { "Right", "Top", "Back", "Left", "Bottom", "Front" } else { "X", "Y", "Z" }
		u8(out, if kind == "Faces" then 0x09 else 0x0a)
		for _, v in values do
			local bits = 0
			for i, key in keys do
				if v and v[key] then
					bits += 2 ^ (i - 1)
				end
			end
			u8(out, bits)
		end
	elseif kind == "BrickColor" then
		u8(out, 0x0b)
		words(out, values, function(v) return v and v.Number or 0 end)
	elseif name == "Color3uint8" then
		u8(out, 0x1a)
		local count = #values
		local data, pos = reserve(out, 3 * count)
		for _, v in values do
			buffer.writeu8(data, pos, if v then colorByte(v.R) else 0)
			buffer.writeu8(data, pos + count, if v then colorByte(v.G) else 0)
			buffer.writeu8(data, pos + 2 * count, if v then colorByte(v.B) else 0)
			pos += 1
		end
	elseif kind == "Color3" then
		u8(out, 0x0c)
		floats(out, values, "R")
		floats(out, values, "G")
		floats(out, values, "B")
	elseif kind == "Vector2" then
		u8(out, 0x0d)
		floats(out, values, "X")
		floats(out, values, "Y")
	elseif kind == "Vector3" then
		u8(out, 0x0e)
		vectors(out, values)
	elseif kind == "CFrame" then
		local optional = name == "WorldPivotData"
		if optional then
			u8(out, 0x1e)
		end
		u8(out, 0x10)
		for _, v in values do
			rotation(out, v)
		end
		vectors(out, values)
		if optional then
			u8(out, 0x02)
			booleans(out, values)
		end
	elseif kind == "EnumItem" then
		u8(out, 0x12)
		words(out, values, function(v) return v and v.Value or 0 end)
	elseif kind == "Instance" then
		u8(out, 0x13)
		referents(out, values, refs)
	elseif kind == "Vector3int16" then
		u8(out, 0x14)
		local data, pos = reserve(out, 6 * #values)
		for _, v in values do
			buffer.writei16(data, pos, v and v.X or 0)
			buffer.writei16(data, pos + 2, v and v.Y or 0)
			buffer.writei16(data, pos + 4, v and v.Z or 0)
			pos += 6
		end
	elseif kind == "NumberSequence" or kind == "ColorSequence" then
		local numeric = kind == "NumberSequence"
		u8(out, if numeric then 0x15 else 0x16)
		for _, v in values do
			if v then
				sequence(out, v, false)
			else
				-- A valid sequence needs keypoints at both endpoints.
				u32(out, 2)
				local stride = if numeric then 12 else 20
				local data, pos = reserve(out, 2 * stride)
				buffer.fill(data, pos, 0, 2 * stride)
				buffer.writef32(data, pos + stride, 1)
			end
		end
	elseif kind == "NumberRange" then
		u8(out, 0x17)
		for _, v in values do
			rawFloats(out, v and v.Min or 0, v and v.Max or 0)
		end
	elseif kind == "Rect" then
		u8(out, 0x18)
		floats(out, values, "Min", "X")
		floats(out, values, "Min", "Y")
		floats(out, values, "Max", "X")
		floats(out, values, "Max", "Y")
	elseif kind == "PhysicalProperties" then
		u8(out, 0x19)
		for _, v in values do
			u8(out, if v then 3 else 0)
			if v then
				rawFloats(out, v.Density, v.Friction, v.Elasticity, v.FrictionWeight, v.ElasticityWeight, v.AcousticAbsorption)
			end
		end
	elseif kind == "Font" then
		u8(out, 0x20)
		for _, v in values do
			packedString(out, v and v.Family or "rbxasset://fonts/families/SourceSansPro.json")
			u16(out, v and v.Weight.Value or 400)
			u8(out, v and v.Style.Value or 0)
			u32(out, 0)
		end
	elseif kind == "Content" then
		u8(out, 0x22)
		content(out, values, refs)
	else
		error("unsupported " .. kind, 0)
	end
	return packed
end

local function build(
	groups: { Group }, refs: Refs, parents: Values,
	readProperties: (Group, Emit, Report) -> (), report: Report, compress: Codec
)
	local count = #parents
	local out: Writer = { data = buffer.create(4096), size = 32 }
	buffer.writestring(out.data, 0, MAGIC)
	buffer.writeu32(out.data, 16, #groups)
	buffer.writeu32(out.data, 20, count)

	-- Most payloads are already in the file. A prepacked payload can be compressed as-is.
	local function finishChunk(name: string, start: number, packed: buffer?)
		local payload = start + 16
		local size = if packed then buffer.len(packed) else out.size - payload
		local length = 0
		if size >= COMPRESSION_THRESHOLD then
			local raw = packed or buffer.create(size)
			if not packed then
				buffer.copy(raw, 0, out.data, payload, size)
			end
			local ok, result = pcall(compress, raw)
			if ok and buffer.len(result) < size then
				length = buffer.len(result)
				packed = result
			elseif not ok then
				report("Writing uncompressed " .. name .. ": " .. tostring(result))
			end
		end
		if packed then
			out.size = payload
			local data, pos = reserve(out, buffer.len(packed))
			buffer.copy(data, pos, packed)
		end
		buffer.writestring(out.data, start, name)
		buffer.writeu32(out.data, start + 4, length)
		buffer.writeu32(out.data, start + 8, size)
		buffer.writeu32(out.data, start + 12, 0)
	end

	for i, group in groups do
		local _, start = reserve(out, 16)
		local objects = group.objects
		u32(out, i - 1)
		packedString(out, group.class)
		u8(out, if group.service then 1 else 0)
		u32(out, #objects)
		referents(out, objects, refs)
		if group.service then
			local data, pos = reserve(out, #objects)
			buffer.fill(data, pos, 1, #objects)
		end
		finishChunk("INST", start)
	end

	for i, group in groups do
		readProperties(group, function(name, engine, kind, values)
			local _, start = reserve(out, 16)
			local ok, result = pcall(property, out, i - 1, name, engine, kind, values, refs, report)
			if ok then
				finishChunk("PROP", start, result)
			else
				out.size = start
				report(group.class .. "." .. name .. ": " .. tostring(result))
			end
		end, report)
	end

	-- Child IDs are 0..count-1, so their deltas are 0 followed by ones.
	local _, start = reserve(out, 16)
	u8(out, 0)
	u32(out, count)
	local data, pos = reserve(out, 4 * count)
	buffer.fill(data, pos, 0, 3 * count + 1)
	buffer.fill(data, pos + 3 * count + 1, 2, count - 1)
	referents(out, parents, refs)
	finishChunk("PRNT", start)

	local tail, ending = reserve(out, 16 + 9)
	buffer.writestring(tail, ending + 16, "</roblox>")
	finishChunk("END\0", ending)
	return buffer.readstring(out.data, 0, out.size)
end

return build
