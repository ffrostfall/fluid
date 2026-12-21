local exception = require("../utils/exception")
local logging = require("../logging")
local reactive_fn_calls = require("../utils/reactive_fn_calls")
local scheduler = require("../scheduler")
local types = require("./types")

local dev_mode = true
local deferred_thread: thread? = nil
local processing_node: { [thread]: Node<unknown> } = setmetatable({}, { __mode = "k" }) :: any
local deferred_nodes: { ReactiveNode<unknown> } = {}
local pending_pool: { { ReactiveNode<unknown> } } = {}
local version = 0

export type SourceNode<T> = {
	last_changed: number,
	state: "clean",
	effect: false,

	cached_value: T,

	dependents: { ReactiveNode<T> },
}

export type StableNode<T> = {
	parent: Node<T> | false,
	children: { Node<T> },

	effect: false,

	state: "clean",
	cached_value: T,

	-- Cleanup functions run when the node dies
	cleanups: { () -> () },
}

export type ReactiveNode<T> = {
	last_changed: number,
	last_evaluation: number,
	parent: Node<T> | false,
	children: { Node<T> },

	--- Describes the effect to run to compute the result of this node.
	effect: types.Effect<T> | false,
	-- async is similar to eager, but unlike eager does not actually update the
	-- value. this is necessary to support a proper async reactive primitive
	evaluation: "eager" | "deferred" | "lazy" | "async",

	-- clean: the cached_value result can be used immediately
	-- dirty: you need to recompute the node
	-- thread: the node is already being recomputed - throw an error!
	-- dead: the node is dead
	state: "clean" | "dirty" | thread | "dead",

	cached_value: T,

	cleanups: { () -> () },

	depending_on: { SourceNode<T> | ReactiveNode<T> },
	dependents: { ReactiveNode<T> },
}

export type Node<T> = ReactiveNode<T> | StableNode<T>

local function find_and_swap_pop<T>(t: { T }, v: T)
	local i = table.find(t, v) :: number
	local n = #t
	t[i] = t[n]
	t[n] = nil
end

local function flush_cleanups<T>(node: Node<T>)
	for _, fn in node.cleanups do
		local ok, err = pcall(fn)

		if not ok then
			logging.warn(logging.errors.cleanup_errored(tostring(err)))
		end
	end

	table.clear(node.cleanups)
end

local function remove_dependencies<T>(node: ReactiveNode<T>)
	for _, dependency in node.depending_on do
		find_and_swap_pop(dependency.dependents, node)
	end
	table.clear(node.depending_on)
end

local function bump_version()
	version += 1
	return version
end

local function get_scope()
	return processing_node[coroutine.running()]
end

local function set_scope(node: Node<any>?)
	processing_node[coroutine.running()] = node
end

local function run_as_unsafe<T..., U...>(node: Node<any>?, fn: (U...) -> T..., ...: U...): T...
	local co = coroutine.running()
	local old = processing_node[co]
	processing_node[co] = node

	local a, b = fn(...)

	processing_node[co] = old
	return a, b
end

local function is_similar(a: unknown, b: unknown): boolean
	local both_are_tables = type(a) == "table"
		and type(b) == "table"
		and not table.isfrozen(a)
		and not table.isfrozen(b)

	return if both_are_tables then false else a == b
end

local function push_dependency_to_active_scope<T>(node: SourceNode<T> | ReactiveNode<T>)
	local scope = get_scope()
	if not (scope and scope.effect) then
		return
	end

	local dependents = node.dependents
	if dependents[#dependents] == scope then
		return
	end

	assert(scope ~= node, `node tried to add itself as dependency`)

	table.insert(dependents, scope)
	table.insert(scope.depending_on, node)
end

local function node_destroy<T>(node: Node<T>)
	flush_cleanups(node)

	local reactive = node :: ReactiveNode<T>
	if reactive.depending_on then
		remove_dependencies(reactive)
		reactive.state = "dead"
	end

	if node.parent then
		find_and_swap_pop(node.parent.children, node)

		node.parent = false
	end

	while node.children[1] do
		node_destroy(node.children[1])
	end
end

local function node_destroy_owned<T>(node: Node<T>)
	while node.children[1] do
		node_destroy(node.children[1])
	end
end

local function effect_yield(thread: thread)
	return exception.new({
		kind = "yielded",
		trace = debug.traceback(thread, logging.errors.graph_effect_yielded()),
	})
end

local function effect_err(err: unknown): exception.Identity
	if exception.is(err) then
		local new_err: exception.Identity = err :: any
		return new_err
	elseif type(err) == "string" then
		return exception.new({
			kind = "invoked",
			trace = debug.traceback(logging.errors.graph_effect_errored(tostring(err))),
			err = err,
		})
	else
		return exception.new({
			kind = "uncaught",
			trace = debug.traceback(logging.errors.unknown(tostring(err))),
			err = tostring(err),
		})
	end
end

local graph = {}

local function graph_run_as<T..., U...>(node: Node<any>?, fn: (U...) -> T..., ...: U...): (boolean, T...)
	if dev_mode and not (node and node.effect and node.evaluation == "async") then
		return reactive_fn_calls.no_yield_call(run_as_unsafe, effect_err, effect_yield, node, fn, ...)
	end

	local previous_processing = get_scope()
	set_scope(node)
	local ok, a, b = xpcall(fn, effect_err, ...)
	set_scope(previous_processing)

	return ok, a, b
end

local function flush_from_thread()
	deferred_thread = nil
	graph.flush_deferred_nodes()
end

local function queue_deferred<T>(node: ReactiveNode<T>)
	table.insert(deferred_nodes, node)

	if deferred_thread == nil then
		deferred_thread = scheduler.defer(flush_from_thread)
	end
end

local function graph_defer_node<T>(node: ReactiveNode<T>)
	if node.state == "dirty" or node.state == "dead" then
		return
	end
	node.state = "dirty"
	queue_deferred(node)
end

local function graph_update_node<T>(node: ReactiveNode<T>): (boolean, string?)
	local should_reevaluate = node.depending_on[1] == nil
	for _, dependency in node.depending_on do
		if dependency.state == "dirty" then
			local ok, err = graph_update_node(dependency :: ReactiveNode<T>)

			if not ok then
				node.state = "clean"
				return false, err
			end
		end

		if dependency.last_changed > node.last_evaluation then
			should_reevaluate = true
			break
		end
	end

	if not should_reevaluate then
		node.state = "clean"
		return true, nil
	end

	flush_cleanups(node)
	node_destroy_owned(node)
	remove_dependencies(node)

	node.state = coroutine.running()
	local previous_result = node.cached_value
	local success, res = graph_run_as(node, node.effect, previous_result)

	if node.state == "dead" then
		node_destroy(node)
		return true, nil
	end

	if
		success
		and node.evaluation ~= "async"
		and (node.evaluation == "eager" or not is_similar(previous_result, res))
	then
		node.cached_value = res
		node.last_changed = bump_version()
	end

	node.state = "clean"
	node.last_evaluation = version

	if not success then
		return false, (res :: any).trace
	end

	return true, nil
end

local function graph_evaluate_node<T>(node: SourceNode<T> | ReactiveNode<T>): T
	local state = node.state

	if state == coroutine.running() then
		error(exception.new({
			kind = "fluid",
			trace = debug.traceback(logging.errors.graph_recursive_dependency_coeqnost()),
		}))
	elseif state == "dead" then
		return node.cached_value
	end

	push_dependency_to_active_scope(node)

	if state == "dirty" then
		local ok, err = graph_update_node(node :: ReactiveNode<T>)

		if not ok then
			error(err, 0)
		end
	end

	return node.cached_value
end

local function refresh_node<T>(node: ReactiveNode<T>)
	if node.state ~= "dirty" then
		return
	end

	local ok, err = graph_update_node(node)

	if not ok then
		logging.warn(err :: string)
	end
end

local function graph_invalidate_loop<T>(node: SourceNode<T> | ReactiveNode<T>, pending: { ReactiveNode<unknown> })
	for _, dependent in node.dependents do
		-- a dirty node already invalidated its own dependents
		if dependent.state == "dirty" or dependent.state == "dead" then
			continue
		end

		dependent.state = "dirty"

		if dependent.evaluation == "deferred" then
			queue_deferred(dependent)
		elseif dependent.evaluation ~= "lazy" then
			table.insert(pending, dependent)
		end

		graph_invalidate_loop(dependent, pending)
	end
end

local function invalidate<T>(node: ReactiveNode<T> | SourceNode<T>)
	local pending = table.remove(pending_pool) or {}
	graph_invalidate_loop(node, pending)

	for _, dependent in pending do
		refresh_node(dependent)
	end

	table.clear(pending)
	table.insert(pending_pool, pending)
end

function graph.flush_deferred_nodes()
	if deferred_nodes[1] == nil then
		return
	end

	local nodes = deferred_nodes
	deferred_nodes = {}

	for _, node in nodes do
		refresh_node(node)
	end
end

function graph.create_reactive_node<T>(
	parent: Node<T> | false,
	effect: types.Effect<T> | false,
	evaluation: "eager" | "deferred" | "lazy" | "async",
	cached_value: T
): ReactiveNode<T>
	local node: ReactiveNode<T> = {
		parent = parent,
		last_changed = version,
		last_evaluation = version,

		effect = effect,
		evaluation = evaluation,
		state = "dirty",
		cached_value = cached_value,
		depending_on = {},
		dependents = {},

		children = {},
		cleanups = {},
	}

	if parent then
		table.insert(parent.children, node)
	end

	if evaluation == "deferred" then
		queue_deferred(node)
	end

	return node
end

function graph.create_stable_node<T>(parent: Node<T> | false)
	local node: StableNode<T> = {
		parent = parent,

		effect = false,
		state = "clean",

		cached_value = nil,

		children = {},
		cleanups = {},
	}

	if parent then
		table.insert(parent.children, node)
	end

	return node
end

function graph.create_source_node<T>(value: T): SourceNode<T>
	local node: SourceNode<T> = {
		last_changed = version,
		effect = false,
		cached_value = value,
		state = "clean",
		dependents = {},
	}

	return node
end

function graph.update_node<T>(node: ReactiveNode<T> | SourceNode<T>, value: T)
	if is_similar(node.cached_value, value) then
		return
	end
	node.last_changed = bump_version()
	node.cached_value = value
	invalidate(node)
end

function graph.push_cleanup<T>(scope: Node<T>, cleanup: () -> ())
	table.insert(scope.cleanups, cleanup)
end

function graph.assert_scope<T>(): ReactiveNode<T> | StableNode<T>
	return assert(get_scope(), "reactive scope error thing, TODO error message")
end

function graph.assert_stable_parent<T>(): StableNode<T>
	local scope = get_scope()

	if not scope then
		error(`cannot call {debug.info(2, "n")} without a parent scope`, 2)
	elseif scope.effect ~= false then
		error(
			`cannot call {debug.info(2, "n")} while the parent scope is reactive - this might be a component. consider using untrack() while creating the components.`,
			2
		)
	end

	return scope :: StableNode<T>
end

graph.get_scope = get_scope
graph.set_scope = set_scope
graph.flush_cleanups = flush_cleanups
graph.destroy_owned = node_destroy_owned
graph.defer_node = graph_defer_node
graph.invalidate = invalidate
graph.destroy = node_destroy
graph.run_as_unsafe = run_as_unsafe
graph.push_dependency = push_dependency_to_active_scope
graph.evaluate_node = graph_evaluate_node
graph.run_as = graph_run_as

return graph
