# datastore-kit

[![ci](https://github.com/ReuterAPI/datastore-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/ReuterAPI/datastore-kit/actions/workflows/ci.yml)

Player data for Roblox that survives rejoins, restarts and bad releases.

```luau
local DataStoreKit = require(game.ServerScriptService.DataStoreKit)

local kit = DataStoreKit.new("PlayerData", {
    version = 3,
    template = function()
        return { coins = 0, inventory = {}, lastLogin = 0 }
    end,
    migrations = {
        [2] = function(data)          -- v1 -> v2
            data.coins = data.cash or 0
            data.cash = nil
            return data
        end,
        [3] = function(data)          -- v2 -> v3
            data.inventory = data.items or {}
            data.items = nil
            return data
        end,
    },
})

kit:start()

game.Players.PlayerAdded:Connect(function(player)
    local profile, reason = kit:load(player)
    if not profile then
        -- "held" means the player is still live on another server.
        -- Don't kick on "held", wait for the session to be released.
        warn("no profile for", player.Name, reason)
        return
    end
    print(player.Name, "loaded with", profile.data.coins, "coins")
end)
```

## What it handles

| Problem | Without it | Here |
|---|---|---|
| Two servers load one player | last save wins, the other session is lost | `SessionLock`, one owner at a time, stale claim stolen with a bumped generation |
| Save fails at peak | Roblox throttles, the write is gone | retries with exponential backoff and jitter |
| Schema change ships | old saves crash or load as nil | versioned migrations, each runs once, stops on failure |
| Old server writes after release | overwrites a newer save | generation checked on save |

## The lock

Roblox has no atomic lock that survives a dead server, so the lock here is a timestamped claim with an expiry, not a mutex. If a server dies mid-save another server has to be allowed to take the claim after it expires. The generation counter is how the old holder finds out it lost: its next write gets refused instead of overwriting the newer save.

If you'd rather fail loudly than steal a lock, raise `lockTTL`. If you'd rather never show a player a "wait" screen, leave it at 60 and let the steal happen.

## API

```luau
local kit = DataStoreKit.new(name, options)
kit:start()                        -- heartbeat, autosave, PlayerRemoving, BindToClose
kit:load(player) -> Profile?, reason
kit:save(player) -> boolean, reason?
kit:release(player)
```

`reason` is one of `held` (live on another server), `read_failed`, `lock_error`, `migration_failed`.

## Install

```bash
git clone https://github.com/ReuterAPI/datastore-kit
```

Then in `default.project.json`:

```json
{ "tree": { "$className": "Folder",
  "DataStoreKit": { "$path": "node_modules/@reuterapi/datastore-kit/src" } } }
```

## Tests and CI

```bash
luau tests/run.luau
```

The suite runs outside Roblox. Modules that hold game rules (inventory maths, purchase validation, streak logic, the lock's generation counter) don't call Roblox APIs, so they can run on a CI machine instead of in Studio.

CI runs Selene against a generated Roblox standard library, StyLua in check mode, and the test suite on the Luau CLI. Any of the three failing fails the build.

## Known issues

`acquire` returns `(lock, stolen, error)`, but `heartbeat` and `release` return one boolean and swallow the error in a `pcall`. A DataStore outage and a stolen lock look the same to the caller. Should return `(ok, reason)` like `acquire` does.

`DEFAULT_TTL` is 60s and nothing checks that heartbeats happen inside it. Heartbeat every 90s and you lose the lock with no warning until something overwrites the data later.

`os.time()` is whole seconds, so two servers can disagree about an expiry inside the same second. That's why `expires` is compared with `>` and not `>=`.

MIT.
