local SyncScope = require("SyncScope")
-- Lightroom is authoritative for this installation's Immich tags.
-- Upload sidecars override export-filtered embedded keywords without modifying originals.
local M = {}
function M.enabled()
    return prefs.fullKeywordSync == true
end

local function scope(api)
    return SyncScope.key(api)
end
local function stateFor(api)
    local all = prefs.fullKeywordSyncState or {}
    local key = scope(api)
    all[key] = all[key] or {}
    return all, all[key]
end
local function saveState(all)
    prefs.fullKeywordSyncState = all
end

local function pathFor(keyword)
    local parts, seen = {}, {}
    while keyword do
        assert(not seen[keyword.localIdentifier], "Cycle in Lightroom keyword hierarchy")
        seen[keyword.localIdentifier] = true
        local name = keyword:getName()
        assert(
            name and name ~= "" and not name:find("/", 1, true),
            "Immich tag names cannot contain /: " .. tostring(name)
        )
        table.insert(parts, 1, name)
        keyword = keyword:getParent()
    end
    return table.concat(parts, "/")
end
M.pathFor = pathFor

function M.photoPaths(photo, pathCache)
    local out, seen = {}, {}
    for _, keyword in ipairs(photo:getRawMetadata("keywords") or {}) do
        local path = pathCache and assert(pathCache[keyword.localIdentifier]) or pathFor(keyword)
        if not seen[path] then
            out[#out + 1] = path
            seen[path] = true
        end
    end
    table.sort(out)
    return out
end

function M.catalogKeywordMap()
    local out = {}
    local function visit(keywords, parent)
        for _, k in ipairs(keywords) do
            local name = k:getName()
            assert(name ~= "" and not name:find("/", 1, true), "Ambiguous keyword: " .. name)
            local path = parent == "" and name or parent .. "/" .. name
            out[k.localIdentifier] = path
            visit(k:getChildren(), path)
        end
    end
    visit(LrApplication.activeCatalog():getKeywords(), "")
    return out
end

function M.catalogPaths()
    local paths = {}
    local function visit(keywords)
        for _, k in ipairs(keywords) do
            paths[#paths + 1] = pathFor(k)
            visit(k:getChildren())
        end
    end
    visit(LrApplication.activeCatalog():getKeywords())
    table.sort(paths)
    return paths
end

local function xml(s)
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"):gsub("'", "&apos;"))
end
function M.sidecarXML(paths)
    local items = {}
    for _, path in ipairs(paths) do
        items[#items + 1] = "<rdf:li>" .. xml(path) .. "</rdf:li>"
    end
    local bag = "<rdf:Bag>" .. table.concat(items) .. "</rdf:Bag>"
    -- TagsList has priority in Immich, preserves literal | in names, and uses / for hierarchy.
    return '<?xml version="1.0" encoding="UTF-8"?>\n'
        .. '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
        .. '<rdf:Description rdf:about="" xmlns:digiKam="http://www.digikam.org/ns/1.0/"'
        .. ' xmlns:dc="http://purl.org/dc/elements/1.1/">'
        .. "<digiKam:TagsList>"
        .. bag
        .. "</digiKam:TagsList>"
        .. "<dc:subject>"
        .. bag
        .. "</dc:subject>"
        .. "</rdf:Description></rdf:RDF></x:xmpmeta>"
end

function M.createSidecar(photo)
    local path = LrPathUtils.child(
        LrPathUtils.getStandardFilePath("temp"),
        "immich-tags-" .. import("LrUUID").generateUUID() .. ".xmp"
    )
    local f = assert(io.open(path, "wb"))
    local ok, err = f:write(M.sidecarXML(M.photoPaths(photo)))
    f:close()
    assert(ok, err)
    return path
end

local function request(api, method, path, body)
    local result
    if method == "GET" then
        result = api:doGetRequest(path)
    else
        result = api:doCustomRequest(method, path, body)
    end
    assert(result ~= nil, "Immich tag sync failed: " .. method .. " " .. path)
    return result
end

function M.syncPaths(api, id, paths)
    local desired = {}
    for _, p in ipairs(paths) do
        desired[p] = true
    end
    local asset = request(api, "GET", "/assets/" .. id)
    local current = {}
    for _, t in ipairs(asset.tags or {}) do
        current[t.value] = t
    end
    local missing = {}
    for _, p in ipairs(paths) do
        if not current[p] then
            missing[#missing + 1] = p
        end
    end
    if #missing > 0 then
        local tags = request(api, "PUT", "/tags", { tags = missing })
        local ids = {}
        for _, t in ipairs(tags) do
            if desired[t.value] then
                ids[#ids + 1] = t.id
            end
        end
        assert(#ids == #missing, "Immich returned incomplete tag upsert")
        request(api, "PUT", "/tags/assets", { tagIds = ids, assetIds = { id } })
    end
    for value, tag in pairs(current) do
        if not desired[value] then
            local result = request(api, "DELETE", "/tags/" .. tag.id .. "/assets", { ids = { id } })
            for _, item in ipairs(result) do
                assert(item.success ~= false, "Could not remove obsolete tag " .. value)
            end
        end
    end
    local verify = request(api, "GET", "/assets/" .. id)
    local got = {}
    for _, t in ipairs(verify.tags or {}) do
        got[t.value] = true
    end
    for value in pairs(desired) do
        assert(got[value], "Missing tag after sync: " .. value)
    end
    for value in pairs(got) do
        assert(desired[value], "Unexpected tag after sync: " .. value)
    end
end

function M.syncPhoto(api, photo, id)
    assert(api:waitForAssetReady(id, 120), "Immich ingest not ready; tag sync must be retried: " .. id)
    local paths = M.photoPaths(photo)
    M.syncPaths(api, id, paths)
    local all, cache = stateFor(api)
    cache[id] = { lrid = photo.localIdentifier, signature = table.concat(paths, "\n") }
    saveState(all)
end

-- No admin-only queue status (GET /jobs) is needed to reconcile tags safely:
-- * syncPhoto waits until Immich finished ingesting a fresh upload (its thumbnail
--   exists, which Immich generates after metadata extraction), so extraction of the
--   uploaded file and sidecar cannot overwrite the reconciled assignments afterwards;
-- * since Immich 3, tags assigned or removed through the API stay locked until Immich
--   has rewritten the asset's sidecar, so a later metadata extraction cannot revert
--   them either (and sidecar writes never trigger a re-extraction).
-- Besides requiring an admin key (#160), GET /jobs is deprecated since Immich 2.4 and
-- counts failed jobs of the whole library, which made tag sync fail for unrelated files.
function M.mirrorCatalog(api)
    local paths = M.catalogPaths()
    -- Never prune after an empty/failed catalog read.
    assert(#paths > 0, "Refusing global tag cleanup with an empty Lightroom hierarchy")
    local wanted = {}
    for _, p in ipairs(paths) do
        wanted[p] = true
    end
    for first = 1, #paths, 200 do
        local batch = {}
        for i = first, math.min(first + 199, #paths) do
            batch[#batch + 1] = paths[i]
        end
        request(api, "PUT", "/tags", { tags = batch })
    end
    -- Ingest of assets outside this run (other clients, external libraries) can create
    -- tags concurrently. Repeat the cleanup until two consecutive reads, a second apart,
    -- find nothing obsolete.
    local clean = 0
    for _ = 1, 30 do
        local obsolete, actual = {}, {}
        for _, t in ipairs(request(api, "GET", "/tags")) do
            actual[t.value] = true
            if not wanted[t.value] then
                obsolete[#obsolete + 1] = t
            end
        end
        for p in pairs(wanted) do
            assert(actual[p], "Missing catalog tag: " .. p)
        end
        if #obsolete == 0 then
            clean = clean + 1
            if clean >= 2 then
                return
            end
        else
            clean = 0
            -- Children first; deleting a parent removes its subtree.
            table.sort(obsolete, function(a, b)
                return #a.value > #b.value
            end)
            for _, t in ipairs(obsolete) do
                local _, err, status = api:doCustomRequest("DELETE", "/tags/" .. t.id, {})
                -- 404/400: already gone with its deleted parent.
                assert(not err or status == 404 or status == 400, "Immich tag sync failed: DELETE /tags/" .. t.id)
            end
        end
        LrTasks.sleep(1)
    end
    error("Immich tags kept changing during the catalog mirror; retry the publication")
end

-- Remembered asset IDs also cover photos removed from a publish collection.
-- Read current Lightroom assignments every time, but only contact Immich for
-- changed assignments and this run's uploads. This keeps normal publishing fast.
function M.syncChangedCatalogAssets(api, records)
    local all, cache = stateFor(api)
    local catalog = LrApplication.activeCatalog()
    local mapping = {}
    local pathCache = M.catalogKeywordMap()
    for id, item in pairs(cache) do
        mapping[id] = item.lrid
    end
    local function visit(node)
        for _, col in ipairs(node:getChildCollections() or {}) do
            for _, pp in ipairs(col:getPublishedPhotos()) do
                local id = pp:getRemoteId()
                if id and id ~= "" then
                    mapping[id] = pp:getPhoto().localIdentifier
                end
            end
        end
        for _, child in ipairs(node:getChildCollectionSets() or {}) do
            visit(child)
        end
    end
    -- Bootstrap each known service once, even when the current upload already
    -- populated the cache. New services are discovered without rescanning old ones.
    local bootstrapped = prefs.fullKeywordSyncBootstrapped or {}
    for _, service in ipairs(catalog:getPublishServices()) do
        if service:getPluginId():sub(1, #_PLUGIN.id) == _PLUGIN.id and SyncScope.matchesService(api, service) then
            local key = scope(api) .. "\n" .. tostring(service.localIdentifier)
            if not bootstrapped[key] then
                visit(service)
                bootstrapped[key] = true
            end
        end
    end
    local forced = {}
    for _, rec in pairs(records or {}) do
        mapping[rec.assetId] = rec.photo.localIdentifier
        forced[rec.assetId] = true
    end
    local checked = 0
    for id, lrid in pairs(mapping) do
        local photo = catalog:getPhotoByLocalId(lrid)
        if photo then
            local paths = M.photoPaths(photo, pathCache)
            local signature = table.concat(paths, "\n")
            if forced[id] or not cache[id] or cache[id].signature ~= signature then
                -- Deleted/replaced IDs in older collection records must not abort a publish.
                local asset, err = api:doGetRequestAllow404("/assets/" .. id)
                assert(not err, err)
                if asset and not asset.isTrashed then
                    M.syncPhoto(api, photo, id)
                    cache[id] = { lrid = lrid, signature = signature }
                else
                    cache[id] = nil
                end
            end
        else
            cache[id] = nil
        end
        checked = checked + 1
        if checked % 100 == 0 then
            LrTasks.yield()
        end
    end
    saveState(all)
    prefs.fullKeywordSyncBootstrapped = bootstrapped
end

function M.finishPublish(api, records, failures)
    if not M.enabled() then
        return true
    end
    while M.busy do
        LrTasks.sleep(0.1)
    end
    M.busy = true
    local ok, err = LrTasks.pcall(function()
        M.syncChangedCatalogAssets(api, records)
        if prefs.mirrorCatalogTags then
            M.mirrorCatalog(api)
        end
    end)
    M.busy = false
    if not ok then
        local message = "Lightroom/Immich tag sync incomplete: " .. tostring(err)
        log:error(message)
        if failures then
            failures[#failures + 1] = message
        else
            error(message)
        end
    end
    prefs.fullKeywordSyncLastResult = {
        success = ok,
        error = not ok and tostring(err) or nil,
        completedAt = import("LrDate").currentTime(),
    }
    return ok
end
return M
