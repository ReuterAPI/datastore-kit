--!strict
-- DataStoreKit: player data that survives rejoins, restarts and bad releases.
--
-- The four failures this exists for, in the order they actually bite:
--   1. Two servers load the same player        -> SessionLock, one owner at a time
--   2. A save fails at peak                    -> bounded retries with backoff
--   3. A schema change ships                   -> versioned migrations, applied once
--   4. A stolen session still writes           -> generation check inside the write
--
-- Point 4 is the one most implementations get wrong: the check has to happen in the
-- same UpdateAsync callback as the write, or it is a race with a comment on it.

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

local SessionLock = require(script.SessionLock)

local DataStoreKit = {}
DataStoreKit.__index = DataStoreKit

export type Options = {
	template: (() -> { [string]: any })?,
	version: number?,
	migrations: { [number]: (data: { [string]: any }) -> { [string]: any } }?,
	retries: number?,
	lockTTL: number?,
	heartbeat: number?,
	autosave: number?,
}

export type Profile = {
	key: string,
	data: { [string]: any },
	version: number,
	generation: number,
	dirty: boolean,
}

local DEFAULTS: Options = {
	template = function()
		return {}
	end,
	version = 1,
	migrations = {},
	retries = 5,
	lockTTL = 60,
	heartbeat = 20,
	autosave = 120,
}

local function backoff(attempt: number): number
	local base = 0.5
	return base * (2 ^ (attempt - 1)) + math.random() * base
end

function DataStoreKit.new(name: string, options: Options)
	local opts: Options = table.clone(DEFAULTS)
	for key, value in pairs(options :: any) do
		(opts :: any)[key] = value
	end

	local self = setmetatable({}, DataStoreKit)
	self.name = name
	self.options = opts
	self.store = DataStoreService:GetDataStore(name)
	self.claims = DataStoreService:GetDataStore(name .. "_claims")
	self.sessions = {} :: { [Player]: Profile }
	self.connections = {}
	return self
end

-- Retries a DataStore call with exponential backoff and jitter. Roblox throws on
-- throttle; treating that as fatal is how saves get lost at peak.
function DataStoreKit:_retry<T>(label: string, fn: () -> T): (boolean, T?, string?)
	local lastError: string? = nil
	for attempt = 1, self.options.retries :: number do
		local ok, result = pcall(fn)
		if ok then
			return true, result :: T, nil
		end
		lastError = tostring(result)
		warn(("[DataStoreKit] %s failed (%d/%d): %s"):format(label, attempt, self.options.retries :: number, lastError))
		if attempt < (self.options.retries :: number) then
			task.wait(backoff(attempt))
		end
	end
	return false, nil, lastError
end

-- Applies migrations from fromVersion up to the current version.
-- Refuses to advance past a failing step rather than half-migrating a profile.
function DataStoreKit:_migrate(data: any, fromVersion: number): { [string]: any }
	local current = fromVersion
	while current < (self.options.version :: number) do
		local nextVersion = current + 1
		local step = self.options.migrations and self.options.migrations[nextVersion]
		if step then
			local ok, result = pcall(step, data)
			if not ok then
				error(("migration to v%d failed for %s: %s"):format(nextVersion, self.name, tostring(result)), 0)
			end
			data = result
		end
		current = nextVersion
	end
	return data
end

function DataStoreKit:load(player: Player): (Profile?, string?)
	local key = "u_" .. tostring(player.UserId)
	local owner = tostring(game.JobId)

	local lock, _, lockErr = SessionLock.acquire(self.claims, key, owner, self.options.lockTTL)
	if not lock then
		if lockErr then
			return nil, "lock_error: " .. lockErr
		end
		return nil, "held"
	end

	local ok, stored, err = self:_retry("load " .. key, function()
		return self.store:GetAsync(key)
	end)

	if not ok then
		SessionLock.release(self.claims, key, lock)
		return nil, "read_failed: " .. tostring(err)
	end

	local data
	local version
	if stored == nil then
		data = (self.options.template :: () -> { [string]: any })()
		version = self.options.version :: number
	else
		data = stored.data
		version = stored.version or 1
	end

	local migratedOk, migrated = pcall(function()
		return self:_migrate(data, version)
	end)
	if not migratedOk then
		SessionLock.release(self.claims, key, lock)
		return nil, "migration_failed: " .. tostring(migrated)
	end

	local profile: Profile = {
		key = key,
		data = migrated,
		version = self.options.version :: number,
		generation = lock.generation,
		dirty = false,
	}

	self.sessions[player] = profile
	return profile, nil
end

-- Returns (saved, reason).
function DataStoreKit:save(player: Player): (boolean, string?)
	local profile = self.sessions[player]
	if not profile then
		return false, "no_session"
	end

	local refused = false

	local ok, _, err = self:_retry("save " .. profile.key, function()
		return self.store:UpdateAsync(profile.key, function(current: any)
			local storedGeneration = if type(current) == "table" then (current.generation or 0) else 0

			-- A newer session has already written this key. Writing now would
			-- overwrite its data with ours. Refuse, inside the same callback, so
			-- there is no window between the check and the write.
			if storedGeneration > profile.generation then
				refused = true
				return nil
			end

			return {
				version = profile.version,
				data = profile.data,
				generation = profile.generation,
				jobId = tostring(game.JobId),
				updatedAt = os.time(),
			}
		end)
	end)

	if refused then
		return false, "stale_session"
	end
	if not ok then
		return false, tostring(err)
	end

	profile.dirty = false
	return true, nil
end

function DataStoreKit:release(player: Player)
	local profile = self.sessions[player]
	if not profile then
		return
	end

	self:save(player)
	SessionLock.release(self.claims, profile.key, {
		owner = tostring(game.JobId),
		generation = profile.generation,
		expires = 0,
	})
	self.sessions[player] = nil
end

function DataStoreKit:start()
	local heartbeatThread = task.spawn(function()
		while true do
			task.wait(self.options.heartbeat :: number)
			for player, profile in pairs(self.sessions) do
				if player.Parent == nil then
					continue
				end
				SessionLock.heartbeat(self.claims, profile.key, {
					owner = tostring(game.JobId),
					generation = profile.generation,
					expires = 0,
				}, self.options.lockTTL)
			end
		end
	end)

	local autosaveThread = task.spawn(function()
		while true do
			task.wait(self.options.autosave :: number)
			for player, profile in pairs(self.sessions) do
				if player.Parent and profile.dirty then
					self:save(player)
				end
			end
		end
	end)

	table.insert(
		self.connections,
		Players.PlayerRemoving:Connect(function(player)
			self:release(player)
		end)
	)

	-- BindToClose gets ~30 seconds. Saving players in parallel is the only way a
	-- full server fits inside it.
	table.insert(
		self.connections,
		game:BindToClose(function()
			if RunService:IsStudio() then
				return
			end
			for player in pairs(self.sessions) do
				task.spawn(function()
					self:save(player)
				end)
			end
			task.wait(25)
		end)
	)

	return {
		stop = function()
			task.cancel(heartbeatThread)
			task.cancel(autosaveThread)
			for _, connection in self.connections do
				connection:Disconnect()
			end
		end,
	}
end

return DataStoreKit
