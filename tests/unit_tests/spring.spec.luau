local TEST, CASE, CHECK = require("@vendor/testkit").test()
local coefficients = require("@src/anim/spring/coefficients")
local fluid = require("@src/")
local hooks = require("@tests/hooks")

local step_scheduler = hooks.scheduler.step

--[=[
	Sandboxes the reactive graph root so we don't need to worry about side effects with implicit dependencies
]=]
local function wrap_root(fn: () -> ())
	return function()
		local destroy = fluid.root(function()
			fn()
		end)
		destroy()
	end
end

TEST(
	"spring",
	wrap_root(function()
		for _, test in
			{
				{ 5, 15, 5, -5, -60, 60, 20 },
				{
					vector.create(5, 10),
					vector.create(10, 5),
					vector.create(-5, -10),
					vector.create(1, 7),
					vector.create(0, 0),
					vector.create(10, 10),
				},
			}
		do
			local spring_target = fluid.source(test[1])
			local spring, controls = fluid.spring(spring_target, 10, 1)
			local data_type = type(test[1])

			local function rng_self_type()
				if data_type == "vector" then
					return vector.create(math.random(), math.random(), math.random())
				end
				return math.random() :: any
			end

			for i = 2, #test do
				local target = test[i]

				CASE(`spring [{test[i - 1]}] to [{target}]`)
				spring_target(target)
				step_scheduler(1 / 60)
				CHECK(spring() ~= target)
				step_scheduler(100)
				CHECK(spring() == target)

				CASE(`spring position`)
				controls({
					position = rng_self_type() * 10,
				})
				step_scheduler(1 / 60)
				CHECK(spring() ~= target)
				step_scheduler(3)
				CHECK(spring() == target)

				CASE(`spring velocity [self-type]`)
				controls({
					velocity = rng_self_type() * 10,
				})
				step_scheduler(1 / 60)
				CHECK(spring() ~= target)
				step_scheduler(3)
				CHECK(spring() == target)

				CASE(`spring impulse [self-type]`)
				controls({
					impulse = rng_self_type() * 10,
				})

				step_scheduler(1 / 60)
				CHECK(spring() ~= target)
				step_scheduler(3)
				CHECK(spring() == target)
			end
		end
	end)
)

TEST("spring coefficients", function()
	CASE("coefficients are continuous around critical damping")
	for _, speed in { 1, 10, 25 } do
		local critical = { coefficients(0.1, 1, speed) }
		local over = { coefficients(0.1, 1.0001, speed) }
		local under = { coefficients(0.1, 0.9999, speed) }

		for i = 1, 4 do
			local tolerance = 1e-3 * math.max(1, math.abs(critical[i]))
			CHECK(math.abs(critical[i] - over[i]) < tolerance)
			CHECK(math.abs(critical[i] - under[i]) < tolerance)
		end
	end
end)

TEST(
	"spring sleeping",
	wrap_root(function()
		CASE("does not sleep while moving quickly through the target")
		local spring, controls = fluid.spring(0, 10, 1)
		local dt = 1 / 60

		-- start just above the target so the next step lands on it with a large negative velocity
		local pos_pos, pos_vel = coefficients(dt, 1, 10)
		controls({
			position = pos_vel / pos_pos,
			velocity = -1,
		})

		step_scheduler(dt)
		step_scheduler(dt)
		CHECK(spring() < -0.005)
		step_scheduler(10)
		CHECK(spring() == 0)
	end)
)

return nil
