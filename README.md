# datastore-kit

[![ci](https://github.com/ReuterAPI/datastore-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/ReuterAPI/datastore-kit/actions/workflows/ci.yml)

Player data that survives rejoins, restarts and bad releases.

Small, boring, and built from the four failures that actually cost players their items.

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
        -- Do not kick on "held"; wait for the session to be released.
        warn("no profile for", player.Name, reason)
        return
    end
    print(player.Name, "loaded with", profile.data.coins, "coins")
end)
```

## Why each part exists

| Problem | What happens without it | What this does |
|---|---|---|
| Two servers load one player | the last save wins, the other player's session is silently lost | `SessionLock` gives one owner at a time; a stale claim is stolen with a bumped generation |
| A save fails at peak | Roblox throws on throttle, the write vanishes | bounded retries with exponential backoff and jitter |
| A schema change ships | old saves crash the new code, or load as nil | versioned migrations, applied once, refusing to advance on failure |
| A released session still writes | an old server overwrites a newer save | generation check on save |

## The one design decision worth arguing about

Roblox has no atomic lock that survives a dead server. So the lock here is a
**timestamped claim with an expiry**, not a mutex. A server that dies mid-save
must not strand a player's data forever, which means another server has to be
allowed to take the claim after it expires. The generation counter is how the
previous holder finds out it lost: its next write is refused instead of clobbering
a newer save.

If you would rather fail loudly than steal a lock, set `lockTTL` high. If you would
rather never show the player a "wait" screen, keep it at 60 and let the steal happen.

## API

```luau
local kit = DataStoreKit.new(name, options)
kit:start()                        -- heartbeat, autosave, PlayerRemoving, BindToClose
kit:load(player) -> Profile?, reason
kit:save(player) -> boolean, reason?
kit:release(player)
```

`reason` is one of `held` (live on another server), `read_failed`, `lock_error`,
`migration_failed`.

## Install

Rojo:

```bash
git clone https://github.com/ReuterAPI/datastore-kit
# then in default.project.json
```

```json
{ "tree": { "$className": "Folder",
  "DataStoreKit": { "$path": "node_modules/@reuterapi/datastore-kit/src" } } }
```

## Tests

```bash
# from the repo root, with the Luau CLI on your PATH
luau tests/run.luau
```

The suite runs outside Roblox. Anything that holds a game rule — inventory maths,
purchase validation, streak logic, the lock's generation counter — is written with no
Roblox API calls so it can be tested on a CI machine instead of by pressing Play.

CI runs it on every push. A red suite fails the build.

## CI

``.github/workflows/ci.yml` runs Selene against a generated Roblox standard library, checks formatting with StyLua, and runs the test suite on the Luau CLI. Lint, format or tests failing fails the build.

## Tests

```bash
# from the repo root, with the Luau CLI on your PATH
luau tests/run.luau
```

The suite runs outside Roblox. Anything that holds a game rule — inventory maths,
purchase validation, streak logic, the lock's generation counter — is written with no
Roblox API calls so it can be tested on a CI machine instead of by pressing Play.

CI runs it on every push. A red suite fails the build.

## Licence

MIT.
