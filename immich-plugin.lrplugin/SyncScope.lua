-- Do not mix asset IDs from different catalogs, servers or authenticated owners.
local M = {}
function M.key(api)
    assert(api.userId, "Immich account identity is unavailable; reconnect before synchronizing")
    return LrApplication.activeCatalog():getPath() .. "\n" .. api.url:gsub("/+$", "") .. "\n" .. api.userId
end
function M.registerService(api, service)
    local all = prefs.publishServiceTargets or {}
    local catalog = LrApplication.activeCatalog():getPath()
    all[catalog] = all[catalog] or {}
    all[catalog][tostring(service.localIdentifier)] = M.key(api)
    prefs.publishServiceTargets = all
end
function M.matchesService(api, service)
    local all = prefs.publishServiceTargets or {}
    local entries = all[LrApplication.activeCatalog():getPath()] or {}
    return entries[tostring(service.localIdentifier)] == M.key(api)
end
return M
