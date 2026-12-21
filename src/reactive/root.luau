local graph = require("./graph")
local types = require("./types")

local function root<T...>(fn: (destroy: types.Cleanup) -> T...): (types.Cleanup, T...)
	local node = graph.create_stable_node(graph.get_scope() or false)
	local destroyed = false

	local function destroy()
		assert(not destroyed, "root already destroyed")
		destroyed = true

		graph.destroy(node)
	end

	local results = { n = 0 }

	local success, result = graph.run_as(node, function()
		results = table.pack(fn(destroy)) :: any
		return nil
	end)

	if not success then
		destroyed = true
		graph.destroy(node)
		error(result.trace, 0)
	end

	return destroy, (table.unpack :: any)(results, 1, results.n)
end

return root
