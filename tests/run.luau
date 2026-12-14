--!strict
-- SessionLock, tested against a fake DataStore.
--
-- The lock is the one piece of this repo a reviewer should be suspicious of, because
-- "eventually consistent" and "mutex" are a bad pair. So it is tested directly, with
-- a store that behaves like UpdateAsync (callback sees the current value, returning
-- nil writes nothing) and nothing else.
--
-- Time is simulated with a negative TTL instead of sleeping: a claim written with
-- ttl = -1 is already expired, which is exactly the state a dead server leaves behind.

local Harness = require("./harness")
local SessionLock = require("../src/SessionLock")

local eq = Harness.eq
local truthy = Harness.truthy
local falsy = Harness.falsy

-- FakeStore -----------------------------------------------------------------

local FakeStore = {}
FakeStore.__index = FakeStore

function FakeStore.new()
	return setmetatable({ value = nil, writes = 0 }, FakeStore)
end

function FakeStore:GetAsync(_key: string): any
	return self.value
end

function FakeStore:UpdateAsync(_key: string, transform: (any) -> any): any
	local nextValue = transform(self.value)
	if nextValue ~= nil then
		self.value = nextValue
		self.writes += 1
	end
	return self.value
end

local OWNER_A = "job-a"
local OWNER_B = "job-b"
local KEY = "u_1"

-- Acquire -------------------------------------------------------------------

Harness.section("acquire")

Harness.test("first claim on an empty store gets generation 1", function()
	local store = FakeStore.new()
	local lock = SessionLock.acquire(store, KEY, OWNER_A, 60)
	truthy(lock, "lock")
	eq(lock.owner, OWNER_A)
	eq(lock.generation, 1)
end)

Harness.test("a second server is refused while the claim is live", function()
	local store = FakeStore.new()
	SessionLock.acquire(store, KEY, OWNER_A, 60)
	local second = SessionLock.acquire(store, KEY, OWNER_B, 60)
	eq(second, nil)
	eq(store.value.owner, OWNER_A, "owner unchanged")
end)

Harness.test("an expired claim is stolen and the generation increments", function()
	local store = FakeStore.new()
	SessionLock.acquire(store, KEY, OWNER_A, -1)
	local lock, stolen = SessionLock.acquire(store, KEY, OWNER_B, 60)
	truthy(lock, "lock")
	eq(lock.owner, OWNER_B)
	eq(lock.generation, 2)
	truthy(stolen, "reported as stolen")
end)

Harness.test("the same owner re-acquiring does not inflate the generation", function()
	local store = FakeStore.new()
	SessionLock.acquire(store, KEY, OWNER_A, 60)
	local again = SessionLock.acquire(store, KEY, OWNER_A, 60)
	truthy(again)
	eq(again.generation, 1)
end)

Harness.test("a refused acquire does not write", function()
	local store = FakeStore.new()
	SessionLock.acquire(store, KEY, OWNER_A, 60)
	local writes = store.writes
	SessionLock.acquire(store, KEY, OWNER_B, 60)
	eq(store.writes, writes, "write count")
end)

-- Heartbeat -----------------------------------------------------------------

Harness.section("heartbeat")

Harness.test("a valid owner refreshes its expiry", function()
	local store = FakeStore.new()
	local lock = SessionLock.acquire(store, KEY, OWNER_A, 60)
	local before = store.value.expires
	truthy(SessionLock.heartbeat(store, KEY, lock, 600))
	truthy(store.value.expires >= before, "expiry moved forward")
end)

Harness.test("a stale generation cannot refresh", function()
	local store = FakeStore.new()
	local lock = SessionLock.acquire(store, KEY, OWNER_A, -1)
	SessionLock.acquire(store, KEY, OWNER_B, 60)
	falsy(SessionLock.heartbeat(store, KEY, lock, 60), "stale heartbeat")
end)

Harness.test("a stale heartbeat says why", function()
	local store = FakeStore.new()
	local lock = SessionLock.acquire(store, KEY, OWNER_A, -1)
	SessionLock.acquire(store, KEY, OWNER_B, 60)
	local ok, reason = SessionLock.heartbeat(store, KEY, lock, 60)
	falsy(ok, "stale heartbeat")
	eq(reason, "stale")
end)

Harness.test("a store error is returned, not swallowed", function()
	local failing = {
		UpdateAsync = function(_self: any, _key: string, _cb: any): any
			error("throttled")
		end,
	}
	local ok, reason = SessionLock.release(failing :: any, KEY, { owner = OWNER_A, generation = 1, expires = 0 })
	falsy(ok, "failed release")
	truthy(reason ~= nil and string.find(reason, "throttled") ~= nil, "error text kept")
end)

-- Release -------------------------------------------------------------------

Harness.section("release")

Harness.test("the owner releases its own claim", function()
	local store = FakeStore.new()
	local lock = SessionLock.acquire(store, KEY, OWNER_A, 60)
	truthy(SessionLock.release(store, KEY, lock))
	eq(store.value.owner, "")
end)

Harness.test("after release another server can claim immediately", function()
	local store = FakeStore.new()
	local lock = SessionLock.acquire(store, KEY, OWNER_A, 60)
	SessionLock.release(store, KEY, lock)
	local next_ = SessionLock.acquire(store, KEY, OWNER_B, 60)
	truthy(next_, "second claim")
	eq(next_.generation, 2)
end)

Harness.test("a server that lost the claim cannot release it", function()
	local store = FakeStore.new()
	local stale = SessionLock.acquire(store, KEY, OWNER_A, -1)
	SessionLock.acquire(store, KEY, OWNER_B, 60)
	falsy(SessionLock.release(store, KEY, stale), "stale release")
	eq(store.value.owner, OWNER_B, "owner untouched")
end)

-- isHeld --------------------------------------------------------------------

Harness.section("isHeld")

Harness.test("a live claim reads as held", function()
	local now = os.time()
	truthy(SessionLock.isHeld({ owner = OWNER_A, generation = 1, expires = now + 30 }, now))
end)

Harness.test("an expired claim does not", function()
	local now = os.time()
	falsy(SessionLock.isHeld({ owner = OWNER_A, generation = 1, expires = now - 1 }, now))
end)

Harness.test("nil is not held", function()
	falsy(SessionLock.isHeld(nil))
end)

return Harness.finish()
