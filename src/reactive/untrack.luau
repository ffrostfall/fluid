local graph = require("./graph")

local function untrack<T>(source: () -> T): T
	local scope = graph.get_scope()
	if not (scope and scope.effect) then
		return source()
	end

	local effect = scope.effect
	scope.effect = false :: any

	local ok, value = pcall(source)

	scope.effect = effect

	if not ok then
		error(value, 0)
	end

	return value
end

return untrack
