--!strict
-- SessionLock: cross-server mutex built on UpdateAsync.
--
-- Roblox has no atomic lock primitive that survives a server dying, so the lock is
-- a timestamped claim that any server may steal once it goes stale. Staleness is
-- the whole design: a server that dies mid-save must not strand a player's data
-- forever, so every claim carries an expiry and every steal bumps a generation
-- counter that the previous holder can detect on its next write.

local SessionLock = {}
SessionLock.__index = SessionLock

local DEFAULT_TTL = 60        -- seconds a claim stays valid without a heartbeat
local STEAL_GRACE = 5         -- extra seconds before another server may take it

export type LockInfo = {
	owner: string,
	generation: number,
	expires: number,
}

function SessionLock.isHeld(lock: LockInfo?, now: number): boolean
	if not lock then
		return false
	end
	return lock.expires > (now or os.time())
end

-- Returns (lockedInfo, stolen) or (nil, false) when a live holder exists.
function SessionLock.acquire(store: DataStore, key: string, owner: string, ttl: number?)
	local now = os.time()
	local life = ttl or DEFAULT_TTL
	local acquired, stolen = nil, false

	local ok, err = pcall(function()
		store:UpdateAsync(key, function(current)
			if type(current) ~= "table" then
				return { owner = owner, generation = 1, expires = now + life }
			end

			if current.expires and current.expires > now then
				-- Somebody else holds it and has not expired. Refuse.
				if current.owner ~= owner then
					return nil
				end
				-- Same owner re-acquiring: refresh instead of stacking generations.
				return {
					owner = owner,
					generation = current.generation or 1,
					expires = now + life,
				}
			end

			-- Expired claim: take it, and bump the generation so the old holder
			-- learns on write that it lost the session.
			stolen = current.expires ~= nil
			return {
				owner = owner,
				generation = (current.generation or 0) + 1,
				expires = now + life,
			}
		end)

		local value = store:GetAsync(key)
		if value and value.owner == owner then
			acquired = value
		end
	end)

	if not ok then
		return nil, false, tostring(err)
	end
	return acquired, stolen, nil
end

function SessionLock.heartbeat(store: DataStore, key: string, info: LockInfo, ttl: number?): boolean
	local now = os.time()
	local life = ttl or DEFAULT_TTL
	local refreshed = false

	pcall(function()
		store:UpdateAsync(key, function(current)
			if type(current) ~= "table" then
				return nil
			end
			if current.generation ~= info.generation or current.owner ~= info.owner then
				return nil
			end
			refreshed = true
			return { owner = info.owner, generation = info.generation, expires = now + life }
		end)
	end)

	return refreshed
end

function SessionLock.release(store: DataStore, key: string, info: LockInfo): boolean
	local released = false
	pcall(function()
		store:UpdateAsync(key, function(current)
			if type(current) ~= "table" then
				return nil
			end
			if current.generation ~= info.generation then
				return nil
			end
			released = true
			return {
				owner = "",
				generation = info.generation,
				expires = os.time() - STEAL_GRACE,
			}
		end)
	end)
	return released
end

return setmetatable({}, {
	__call = function()
		return SessionLock
	end,
})
