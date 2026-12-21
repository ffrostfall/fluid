local graph = require("../reactive/graph")
local oklab = require("../utils/oklab")
local read = require("../utils/read")
local types = require("../reactive/types")

local active_animations = {}

local function vector_lerp(a: vector, b: vector, t: number): vector
	return a + (b - a) * t
end

local function general_lerp(a: any, b: any, t: number): any
	return a + (b - a) * t
end

local function method_lerp(a: any, b: any, t: number): any
	return a:Lerp(b, t)
end

local lerp_functions: { [string]: (a: any, b: any, t: number) -> any } = {
	number = math.lerp,
	vector = vector_lerp,
	Vector3 = vector_lerp,
	Vector2 = general_lerp,
	Color3 = function(a: Color3, b: Color3, t)
		local initial_vector = oklab.from_srgb(vector.create(a.R, a.G, a.B))
		local goal_vector = oklab.from_srgb(vector.create(b.R, b.G, b.B))
		local interpolated_vector = vector_lerp(initial_vector, goal_vector, t)
		local result_vector = vector.clamp(oklab.to_srgb(interpolated_vector), vector.zero, vector.one)

		return Color3.new(result_vector.x, result_vector.y, result_vector.z)
	end,
	CFrame = method_lerp,
	Rect = function(a: Rect, b: Rect, t: number)
		return Rect.new(general_lerp(a.Min, b.Min, t), general_lerp(a.Max, b.Max, t))
	end,
	UDim = function(a: UDim, b: UDim, t: number)
		return UDim.new(math.lerp(a.Scale, b.Scale, t), math.lerp(a.Offset, b.Offset, t))
	end,
	UDim2 = method_lerp,
}

local lerp = {}

function lerp.create<T>(goal: types.UsedAs<T>, takes: types.UsedAs<number>)
	local initial_value = read(goal)
	assert(lerp_functions[typeof(initial_value)], `cannot lerp a {typeof(initial_value)}`)

	local output: graph.SourceNode<T> = graph.create_source_node(initial_value)

	local function effect()
		active_animations[output] = {
			start = output.cached_value,
			goal = read(goal),

			takes = takes,
			time_passed = 0,
		}

		return nil
	end

	graph.create_reactive_node(graph.assert_stable_parent(), effect, "deferred")

	return function()
		graph.push_dependency(output)
		return output.cached_value
	end
end

function lerp.step(delta_time: number)
	for output, data in active_animations do
		data.time_passed += delta_time
		local kind = typeof(output.cached_value)
		local fn = lerp_functions[kind]
		local takes = read(data.takes)
		local t = if takes > 0 then math.min(data.time_passed / takes, 1) else 1

		if t == 1 then
			active_animations[output] = nil
		end

		local interpolated = fn(data.start, data.goal, t)
		graph.update_node(output, interpolated)
	end
end

return lerp
