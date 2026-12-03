local SyncScope = require("SyncScope")
-- Persistent identity survives stale collection records and overlapping publish runs.
local M = {}
local locks = {}

function M.scope(api, index)
    local service = index.shareAcrossServices and "shared" or tostring(index.serviceId)
    return SyncScope.key(api) .. "\n" .. service
end

function M.get(api, index, photo)
    local all = prefs.primaryAssetIdentity or {}
    local entries = all[M.scope(api, index)] or {}
    return entries[tostring(photo.localIdentifier)]
end

function M.remember(api, index, photo, id)
    local all = prefs.primaryAssetIdentity or {}
    local key = M.scope(api, index)
    all[key] = all[key] or {}
    all[key][tostring(photo.localIdentifier)] = id
    prefs.primaryAssetIdentity = all
end

function M.withLock(api, index, photo, fn)
    local key = M.scope(api, index) .. "\n" .. tostring(photo.localIdentifier)
    while locks[key] do
        LrTasks.sleep(0.1)
    end
    locks[key] = true
    local ok, id, err = LrTasks.pcall(fn)
    locks[key] = nil
    if not ok then
        return nil, tostring(id)
    end
    return id, err
end
return M
