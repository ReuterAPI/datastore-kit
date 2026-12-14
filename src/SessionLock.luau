--!strict
-- SessionLock: cross-server mutex built on UpdateAsync.
--
-- Roblox has no atomic lock that survives a server dying, so the lock is a
-- timestamped claim that another server may steal once it goes stale. Staleness is
-- the design: a server that dies mid-save must not strand a player's data forever.
-- Every claim carries an expiry, and every steal bumps a generation counter that the
-- previous holder's next write is checked against.
--
-- Everything happens inside one UpdateAsync callback. Reading the value back
-- afterwards would be two calls and a race between them.

local SessionLock = {}

local DEFAULT_TTL = 60

export type LockInfo = {
	owner: string,
	generation: number,
	expires: number,
}

function SessionLock.isHeld(lock: LockInfo?, now: number?): boolean
	if not lock then
		return false
	end
	return lock.expires > (now or os.time())
end

-- Returns (lock, stolen, error).
-- lock is nil when another server holds a live claim.
function SessionLock.acquire(store: DataStore, key: string, owner: string, ttl: number?): (LockInfo?, boolean, string?)
	local now = os.time()
	local life = ttl or DEFAULT_TTL
	local acquired: LockInfo? = nil
	local stolen = false

	local ok, err = pcall(function()
		store:UpdateAsync(key, function(current: any)
			if type(current) ~= "table" then
				acquired = { owner = owner, generation = 1, expires = now + life }
				return acquired
			end

			local expires = current.expires or 0
			local isLive = expires > now

			if isLive and current.owner ~= owner then
				-- Somebody else holds it. Returning nil tells UpdateAsync to write
				-- nothing, which is the refusal.
				acquired = nil
				return nil
			end

			local generation = current.generation or 0
			if current.owner ~= owner then
				-- Taking over an expired claim: bump the generation so the previous
				-- holder learns on its next write that it lost the session.
				stolen = current.owner ~= nil and current.owner ~= "" and not isLive
				generation += 1
			end

			acquired = { owner = owner, generation = generation, expires = now + life }
			return acquired
		end)
	end)

	if not ok then
		return nil, false, tostring(err)
	end
	return acquired, stolen, nil
end

-- Returns (true) when the claim was refreshed, or (false, reason) when it was
-- not: "stale" if the claim now belongs to somebody else, or the store error.
function SessionLock.heartbeat(store: DataStore, key: string, info: LockInfo, ttl: number?): (boolean, string?)
	local now = os.time()
	local life = ttl or DEFAULT_TTL
	local refreshed = false

	local ok, err = pcall(function()
		store:UpdateAsync(key, function(current: any)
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

	if not ok then
		return false, tostring(err)
	end
	if not refreshed then
		return false, "stale"
	end
	return true, nil
end

-- Same contract as heartbeat. A stale release writes nothing and says why.
function SessionLock.release(store: DataStore, key: string, info: LockInfo): (boolean, string?)
	local released = false

	local ok, err = pcall(function()
		store:UpdateAsync(key, function(current: any)
			if type(current) ~= "table" then
				return nil
			end
			if current.generation ~= info.generation or current.owner ~= info.owner then
				return nil
			end
			released = true
			-- Expire it immediately rather than deleting, so a race with a new
			-- server sees "released" instead of "never claimed".
			return { owner = "", generation = info.generation, expires = os.time() - 1 }
		end)
	end)

	if not ok then
		return false, tostring(err)
	end
	if not released then
		return false, "stale"
	end
	return true, nil
end

return SessionLock
