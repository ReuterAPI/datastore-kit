--!strict
-- Harness: the smallest thing that runs outside Roblox.
--
-- No TestEZ, no Jest-Lua, no dependency to pin. The suite runs with
-- `luau tests/run.luau` and exits non-zero on the first failure count.

local Harness = {}

local passed = 0
local failed = 0
local failures: { { string } } = {}

function Harness.test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	if ok then
		passed += 1
		print(("  ok    %s"):format(name))
	else
		failed += 1
		table.insert(failures, { name, tostring(err) })
		print(("  FAIL  %s"):format(name))
		print(("        %s"):format(tostring(err)))
	end
end

local function show(value: any): string
	if type(value) == "string" then
		return ('"%s"'):format(value)
	end
	return tostring(value)
end

function Harness.eq(actual: any, expected: any, label: string?)
	if actual ~= expected then
		error(("%sexpected %s, got %s"):format(if label then label .. ": " else "", show(expected), show(actual)), 2)
	end
end

function Harness.truthy(value: any, label: string?)
	if not value then
		error(("%sexpected a truthy value, got %s"):format(if label then label .. ": " else "", show(value)), 2)
	end
end

function Harness.falsy(value: any, label: string?)
	if value then
		error(("%sexpected a falsy value, got %s"):format(if label then label .. ": " else "", show(value)), 2)
	end
end

function Harness.section(name: string)
	print((""):format())
	print(name)
end

function Harness.finish(): number
	print("")
	if failed == 0 then
		print(("passed %d, failed 0"):format(passed))
		return 0
	end

	print(("passed %d, failed %d"):format(passed, failed))
	for _, failure in ipairs(failures) do
		print(("  - %s: %s"):format(failure[1], failure[2]))
	end

	-- The Luau CLI does not turn a returned number into an exit code, so the suite
	-- has to fail loudly for CI to notice.
	error(("%d test(s) failed"):format(failed), 0)
end

return Harness
