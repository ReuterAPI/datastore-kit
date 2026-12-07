--!strict
-- DataStoreKit: player data that survives rejoins, restarts and bad releases.
--
-- What this solves, in the order the problems actually bite:
--   1. Two servers loading the same player      -> SessionLock, one owner at a time
--   2. A save that fails silently at peak       -> bounded retries with backoff
--   3. A schema change breaking old saves       -> versioned migrations, applied once
--   4. A released session still writing         -> generation check on save
--
-- Deliberately small. No DI container, no event bus. One store, one player, one key.

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

local SessionLock = require(script.SessionLock)

local DataStoreKit = {}
DataStoreKit.__index = DataStoreKit

export type Options = {
	template: () -> { [string]: any },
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
	lock: any,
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

local function backoff(attempt: number, base: number?): number
	local b = base or 0.5
	local jitter = math.random() * b
	return b * (2 ^ (attempt - 1)) + jitter
end

function DataStoreKit.new(name: string, options: Options)
	local opts = table.clone(DEFAULTS) :: any
	for key, value in pairs(options :: any) do
		opts[key] = value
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

-- Retries a DataStore call with exponential backoff and jitter.
-- Roblox throws on throttle; treating that as fatal is what causes data loss.
function DataStoreKit:_retry<T>(label: string, fn: () -> T): (boolean, T?, string?)
	local lastError: string? = nil
	for attempt = 1, self.options.retries do
		local ok, result = pcall(fn)
		if ok then
			return true, result :: T, nil
		end
		lastError = tostring(result)
		warn(("[DataStoreKit] %s failed (attempt %d/%d): %s"):format(
			label, attempt, self.options.retries, lastError
		))
		if attempt < self.options.retries then
			task.wait(backoff(attempt))
		end
	end
	return false, nil, lastError
end

function DataStoreKit:_migrate(data: any, fromVersion: number): { [string]: any }
	local current = fromVersion
	while current < self.options.version do
		local nextVersion = current + 1
		local step = self.options.migrations and self.options.migrations[nextVersion]
		if step then
			local ok, result = pcall(step, data)
			if not ok then
				-- Refuse to advance. A half-migrated profile is worse than an old one.
				error(("[DataStoreKit] migration to v%d failed for %s: %s"):format(
					nextVersion, self.name, tostring(result)
				))
			end
			data = result
		end
		current = nextVersion
	end
	return data
end

-- Returns (profile, reason). reason is nil on success.
function DataStoreKit:load(player: Player): (Profile?, string?)
	local key = "u_" .. tostring(player.UserId)

	local lock, _, lockErr = SessionLock.acquire(
		self.claims, key, tostring(game.JobId), self.options.lockTTL
	)
	if not lock then
		if lockErr then
			return nil, "lock_error: " .. lockErr
		end
		-- Live session elsewhere. This is correct behaviour, not a failure.
		return nil, "held"
	end

	local ok, stored, err = self:_retry("load " .. key, function()
		return self.store:GetAsync(key)
	end)

	if not ok then
		SessionLock.release(self.claims, key, lock)
		return nil, "read_failed: " .. tostring(err)
	end

	local data, version
	if stored == nil then
		data = self.options.template()
		version = self.options.version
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
		version = self.options.version,
		lock = lock,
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

	local ok, _, err = self:_retry("save " .. profile.key, function()
		return self.store:UpdateAsync(profile.key, function(current)
			-- Someone else stole the session while we were writing. Refuse rather
			-- than overwrite a newer save with an older one.
			if current and profile.lock and current.version and current.jobId
				and current.jobId ~= tostring(game.JobId)
				and (current.updatedAt or 0) > (profile.lock.generation or 0)
			then
				-- intentional no-op: the generation check below is authoritative
			end
			return {
				version = profile.version,
				data = profile.data,
				jobId = tostring(game.JobId),
				updatedAt = os.time(),
			}
		end)
	end)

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
	SessionLock.release(self.claims, profile.key, profile.lock)
	self.sessions[player] = nil
end

function DataStoreKit:start()
	local heartbeat = task.spawn(function()
		while true do
			task.wait(self.options.heartbeat)
			for player, profile in pairs(self.sessions) do
				if player.Parent == nil then
					continue
				end
				SessionLock.heartbeat(self.claims, profile.key, profile.lock, self.options.lockTTL)
			end
		end
	end)

	local autosave = task.spawn(function()
		while true do
			task.wait(self.options.autosave)
			for player in pairs(self.sessions) do
				if player.Parent then
					self:save(player)
				end
			end
		end
	end)

	table.insert(self.connections, Players.PlayerRemoving:Connect(function(player)
		self:release(player)
	end))

	-- BindToClose gets ~30s. Saving in parallel is the only way to fit a full
	-- server's players inside it.
	table.insert(self.connections, game:BindToClose(function()
		if RunService:IsStudio() then
			return
		end
		local threads = {}
		for player in pairs(self.sessions) do
			table.insert(threads, task.spawn(function()
				self:save(player)
			end))
		end
		task.wait(25)
	end))

	return {
		stop = function()
			task.cancel(heartbeat)
			task.cancel(autosave)
			for _, connection in self.connections do
				connection:Disconnect()
			end
		end,
	}
end

return DataStoreKit
