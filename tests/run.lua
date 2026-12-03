-- Run from the repository root with Lua 5.1+; no Lightroom or Immich access.
package.path = "immich-plugin.lrplugin/?.lua;" .. package.path
prefs = {}
_PLUGIN = { id = "lrc-immich-plugin" }
log = setmetatable({}, {
    __index = function()
        return function() end
    end,
})
LrTasks = { pcall = pcall, yield = function() end, sleep = function() end }
import = function(name)
    if name == "LrDate" then
        return {
            currentTime = function()
                return 1
            end,
        }
    end
    error("Unexpected SDK import: " .. name)
end
local catalog
LrApplication = {
    activeCatalog = function()
        return catalog
    end,
}
local TagSync = require("TagSync")
local Identity = require("PublishIdentity")
require("Util")
require("PublishTask")
local count = 0
local function test(name, fn)
    prefs = {}
    local ok, err = pcall(fn)
    assert(ok, name .. ": " .. tostring(err))
    count = count + 1
    print("ok " .. count .. " - " .. name)
end
local function keyword(id, name, parent)
    local k = { localIdentifier = id, children = {} }
    function k:getName()
        return name
    end
    function k:getParent()
        return parent
    end
    function k:getChildren()
        return self.children
    end
    function k:getAttributes()
        return { includeOnExport = false }
    end
    if parent then
        table.insert(parent.children, k)
    end
    return k
end
local root = keyword(1, "Places")
local child = keyword(2, 'Park & "Falls"', root)
local photo = {
    localIdentifier = 42,
    getRawMetadata = function()
        return { child, child }
    end,
}
local function baseCatalog()
    return {
        getPath = function()
            return "/catalog"
        end,
        getKeywords = function()
            return { root }
        end,
        getPhotoByLocalId = function(_, id)
            if id == 42 then
                return photo
            end
        end,
        getPublishServices = function()
            return {}
        end,
    }
end
local function tagAPI()
    local state = { old = { id = "old", value = "flat" }, keep = { id = "keep", value = 'Places/Park & "Falls"' } }
    local writes = 0
    local api = {
        url = "https://server",
        userId = "owner",
        waitForAssetReady = function()
            return true
        end,
    }
    function api:doGetRequest(path)
        if path == "/jobs" then
            local q =
                { queueStatus = { isPaused = false }, jobCounts = { failed = 0, active = 0, waiting = 0, delayed = 0 } }
            return { sidecar = q, metadataExtraction = q }
        end
        local tags = {}
        for _, t in pairs(state) do
            tags[#tags + 1] = t
        end
        if path == "/tags" then
            return tags
        end
        return { tags = tags }
    end
    function api:doGetRequestAllow404(path)
        return self:doGetRequest(path)
    end
    function api:doCustomRequest(method, path, body)
        writes = writes + 1
        if path == "/tags" then
            local tags = {}
            for _, v in ipairs(body.tags) do
                local existing
                for _, t in pairs(state) do
                    if t.value == v then
                        existing = t
                    end
                end
                existing = existing or { id = v, value = v }
                tags[#tags + 1] = existing
                state[existing.id] = existing
            end
            return tags
        end
        if path == "/tags/assets" then
            return { count = #body.tagIds }
        end
        if method == "DELETE" then
            local id = path:match("/tags/(.-)/assets") or path:match("/tags/(.+)")
            state[id] = nil
            return { { success = true } }
        end
        error("Unexpected API request: " .. method .. " " .. path)
    end
    return api, state, function()
        return writes
    end
end

test("keyword sync is opt-in and disabled mode makes no requests", function()
    assert(not TagSync.enabled())
    assert(TagSync.finishPublish({}, {}, {}))
end)
test("export-excluded parents and leaves form unique full paths", function()
    local p = TagSync.photoPaths(photo)
    assert(#p == 1 and p[1] == 'Places/Park & "Falls"')
    local x = TagSync.sidecarXML(p)
    assert(x:find("Park &amp; &quot;Falls&quot;", 1, true))
    assert(x:find("digiKam:TagsList", 1, true))
    assert(not x:find("DateTime"))
end)
test("ambiguous separators and hierarchy cycles fail before upload", function()
    assert(not pcall(TagSync.pathFor, keyword(3, "a/b")))
    local k = keyword(4, "loop")
    k.getParent = function()
        return k
    end
    assert(not pcall(TagSync.pathFor, k))
end)
test("exact tag assignments remove obsolete tags and are idempotent", function()
    local api, state, writes = tagAPI()
    TagSync.syncPaths(api, "asset", { 'Places/Park & "Falls"', "Animals/bird" })
    assert(not state.old and state["Animals/bird"])
    local n = writes()
    TagSync.syncPaths(api, "asset", { 'Places/Park & "Falls"', "Animals/bird" })
    assert(writes() == n)
    TagSync.syncPaths(api, "asset", {})
    assert(next(state) == nil)
end)
test("tag API errors are surfaced", function()
    local api = tagAPI()
    api.doCustomRequest = function()
        return nil
    end
    assert(not pcall(TagSync.syncPaths, api, "asset", {}))
end)
test("catalog cache is isolated by catalog and server", function()
    catalog = baseCatalog()
    local api = tagAPI()
    TagSync.syncPhoto(api, photo, "one")
    api.url = "https://other"
    TagSync.syncPhoto(api, photo, "two")
    local n = 0
    for _ in pairs(prefs.fullKeywordSyncState) do
        n = n + 1
    end
    assert(n == 2)
end)
test("first publication bootstraps older records despite a new upload cache entry", function()
    catalog = baseCatalog()
    local visited = 0
    local service = {
        localIdentifier = 1,
        getPluginId = function()
            return _PLUGIN.id .. ".2"
        end,
        getChildCollections = function()
            visited = visited + 1
            return {}
        end,
        getChildCollectionSets = function()
            return {}
        end,
    }
    catalog.getPublishServices = function()
        return { service }
    end
    local api = tagAPI()
    require("SyncScope").registerService(api, service)
    TagSync.syncPhoto(api, photo, "one")
    TagSync.syncChangedCatalogAssets(api, {})
    assert(visited == 1)
    TagSync.syncChangedCatalogAssets(api, {})
    assert(visited == 1)
end)
test("full tag sync does not prune global tags unless catalog mirror is enabled", function()
    catalog = baseCatalog()
    prefs.fullKeywordSync = true
    local api = tagAPI()
    local old = api.doGetRequest
    api.doGetRequest = function(self, path)
        assert(path ~= "/tags", "Global tags should not be touched")
        return old(self, path)
    end
    assert(TagSync.finishPublish(api, {}, {}))
end)
test("mirror includes empty parents and removes obsolete global paths", function()
    catalog = baseCatalog()
    local api, state = tagAPI()
    TagSync.mirrorCatalog(api)
    assert(state.Places and not state.old and state.keep)
    assert(state.keep.value == 'Places/Park & "Falls"')
    catalog.getKeywords = function()
        return {}
    end
    assert(not pcall(TagSync.mirrorCatalog, api), "An empty catalog must not delete all tags")
end)
test("failed completion releases its lock and reports the error", function()
    catalog = baseCatalog()
    prefs.fullKeywordSync = true
    local failures = {}
    local api = tagAPI()
    api.doGetRequest = function()
        return nil
    end
    assert(not TagSync.finishPublish(api, {}, failures))
    assert(#failures == 1 and not TagSync.busy)
end)

-- Reach the actual private publish helpers without exporting test-only production APIs.
local function upvalue(fn, name, seen)
    seen = seen or {}
    if seen[fn] then
        return
    end
    seen[fn] = true
    for i = 1, 100 do
        local n, v = debug.getupvalue(fn, i)
        if not n then
            break
        end
        if n == name then
            return v
        end
        if type(v) == "function" then
            local r = upvalue(v, name, seen)
            if r then
                return r
            end
        end
    end
end
local build = assert(upvalue(PublishTask.processRenderedPhotos, "buildPublishedIdIndex"))
local upload = assert(upvalue(PublishTask.processRenderedPhotos, "uploadPublishPrimary"))
local function fixture(shared, otherOwner)
    catalog = baseCatalog()
    prefs.sharePrimaryAcrossServices = shared
    local function pp(id)
        return {
            id = id,
            edited = true,
            getPhoto = function()
                return photo
            end,
            getRemoteId = function(self)
                return self.id
            end,
            setRemoteId = function(self, v)
                self.id = v
            end,
            setRemoteUrl = function(self, v)
                self.url = v
            end,
        }
    end
    local a, b, foreign = pp("stale"), pp("live"), pp("foreign")
    local service, other = { localIdentifier = 1 }, { localIdentifier = 2 }
    local function col(id, owner, records)
        return {
            localIdentifier = id,
            getService = function()
                return owner
            end,
            getPublishedPhotos = function()
                return records
            end,
        }
    end
    local ca, cb, cc = col(11, service, { a }), col(12, service, { b }), col(13, other, { foreign })
    service.getChildCollections = function()
        return { ca, cb }
    end
    service.getChildCollectionSets = function()
        return {}
    end
    other.getChildCollections = function()
        return { cc }
    end
    other.getChildCollectionSets = function()
        return {}
    end
    catalog.getPublishServices = function()
        return { service, other }
    end
    catalog.withPrivateWriteAccessDo = function(_, fn)
        fn()
    end
    local api = { url = "https://server", userId = "owner", uploaded = 0, replaced = 0 }
    function api:doGetRequestAllow404(path)
        if path ~= "/assets/stale" then
            return { isTrashed = false }
        end
    end
    function api:uploadAsset()
        self.uploaded = self.uploaded + 1
        return "fresh"
    end
    function api:replaceAsset(id)
        self.replaced = self.replaced + 1
        self.replacedId = id
        return "new-id"
    end
    function api:getAssetUrl(id)
        return self.url .. "/photos/" .. id
    end
    local owner = api.userId
    api.userId = otherOwner or owner
    require("SyncScope").registerService(api, other)
    api.userId = owner
    return api, build(ca, api), a, b, foreign
end

test("stale collection IDs reuse a live sibling and update its reference", function()
    local api, index, _, b, foreign = fixture(false)
    local id = upload(api, { publishedPhotoId = "stale" }, photo, "file", nil, index)
    assert(id == "new-id" and api.replacedId == "live" and api.uploaded == 0)
    assert(b.id == id and b.edited and foreign.id == "foreign")
end)
test("canonical ID wins over a stale in-memory collection index", function()
    local api, index = fixture(false)
    Identity.remember(api, index, photo, "canonical")
    assert(upload(api, { publishedPhotoId = "stale" }, photo, "file", nil, index) == "new-id")
    assert(api.replacedId == "canonical")
end)
test("service isolation remains default; sharing updates both services when enabled", function()
    local api, index = fixture(false)
    assert(index.foreign.foreign and #index.records[42] == 2)
    local isolated = Identity.scope(api, index)
    index.serviceId = 2
    assert(Identity.scope(api, index) ~= isolated)
    local api2, index2, _, _, other = fixture(true)
    assert(not index2.foreign.foreign and #index2.records[42] == 3)
    assert(upload(api2, { publishedPhotoId = "live" }, photo, "file", nil, index2) == "new-id")
    assert(other.id == "new-id")
end)
test("shared identity never crosses account or server boundaries", function()
    local api, index, _, _, other = fixture(true, "different-owner")
    assert(index.foreign.foreign and #index.records[42] == 2)
    assert(upload(api, { publishedPhotoId = "live" }, photo, "file", nil, index) == "new-id")
    assert(other.id == "foreign")
    local key = Identity.scope(api, index)
    api.userId = "other"
    assert(Identity.scope(api, index) ~= key)
    api.userId = "owner"
    api.url = "https://other"
    assert(Identity.scope(api, index) ~= key)
end)

test("lookup errors do not create fresh duplicates and release the identity lock", function()
    local api, index = fixture(false)
    api.doGetRequestAllow404 = function()
        return nil, "HTTP 503"
    end
    local id, err = upload(api, {}, photo, "file", nil, index)
    assert(not id and err:find("503") and api.uploaded == 0 and api.replaced == 0)
    api.doGetRequestAllow404 = function()
        return nil
    end
    assert(upload(api, {}, photo, "file", nil, index) == "fresh")
end)
test("catalog failures stop publication instead of silently creating new assets", function()
    local api, index = fixture(false)
    index.error = "Catalog read failed"
    local id, err = upload(api, {}, photo, "file", nil, index)
    assert(not id and err == index.error and api.uploaded == 0)
end)
test("a sibling write timeout is a failed publication with recoverable canonical ID", function()
    local api, index = fixture(false)
    catalog.withPrivateWriteAccessDo = function() end
    local id, err = upload(api, { publishedPhotoId = "live" }, photo, "file", nil, index)
    assert(not id and err:find("Timed out") and Identity.get(api, index, photo) == "new-id")
end)
test("upload sidecars are removed on failure and duplicate responses still sync tags", function()
    prefs.fullKeywordSync = true
    LrDate = {
        currentTime = function()
            return 1
        end,
        timeToW3CDate = function()
            return "2026-01-01T00:00:00"
        end,
    }
    LrPathUtils = {
        leafName = function()
            return "test.jpg"
        end,
    }
    local deleted
    LrFileUtils = {
        delete = function(path)
            deleted = path
        end,
    }
    local create, sync = TagSync.createSidecar, TagSync.syncPhoto
    TagSync.createSidecar = function(p)
        assert(p == photo)
        return "/temporary.xmp"
    end
    local synced = 0
    TagSync.syncPhoto = function(_, p, id)
        assert(p == photo and id == "existing")
        synced = synced + 1
    end
    local api = setmetatable({ url = "https://server", userId = "owner" }, ImmichAPI)
    api.doMultiPartPostRequest = function(_, _, chunks)
        assert(chunks[#chunks].name == "sidecarData")
        error("upload failed")
    end
    assert(not pcall(api.uploadAsset, api, "test.jpg", nil, photo))
    assert(deleted == "/temporary.xmp")
    api.doMultiPartPostRequest = function()
        return { id = "existing", status = "duplicate" }
    end
    assert(api:uploadAsset("test.jpg", nil, photo) == "existing" and synced == 1)
    TagSync.createSidecar, TagSync.syncPhoto = create, sync
end)
test("replacement reasserts tags after copied metadata before deleting predecessor", function()
    prefs.fullKeywordSync = true
    local sync = TagSync.syncPhoto
    local synced = false
    TagSync.syncPhoto = function(_, p, id)
        assert(p == photo and id == "new")
        synced = true
    end
    local api = setmetatable({
        uploadAsset = function()
            return "new"
        end,
        doGetRequestAllow404 = function()
            return { id = "old" }
        end,
        copyAssetMetadata = function()
            return true
        end,
        deleteAsset = function(_, id)
            assert(synced and id == "old")
            return true
        end,
    }, ImmichAPI)
    assert(api:replaceAsset("old", "file", nil, photo) == "new")
    TagSync.syncPhoto = sync
end)
test("asset lookup distinguishes missing IDs from transport and authorization failures", function()
    local api = setmetatable({
        url = "https://server",
        userId = "owner",
        apiBasePath = "/api",
        checkConnectivity = function()
            return true
        end,
        createHeaders = function()
            return {}
        end,
    }, ImmichAPI)
    LrHttp = {
        get = function()
            return "", { status = 404 }
        end,
    }
    local a, err = api:doGetRequestAllow404("/assets/missing")
    assert(not a and not err)
    LrHttp.get = function()
        return nil, nil
    end
    ErrorHandler = { handleError = function() end }
    a, err = api:doGetRequestAllow404("/assets/missing")
    assert(not a and err)
    JSON = require("JSON")
    LrHttp.get = function()
        return "{}", { status = 403 }
    end
    a, err = api:doGetRequestAllow404("/assets/private")
    assert(not a and err)
end)
test("replacement metadata transfer retargets album covers", function()
    local patched = false
    local api = setmetatable({
        doGetRequest = function()
            return { { id = "album", albumThumbnailAssetId = "old" } }
        end,
        doCustomRequest = function(_, method, path, body)
            if path == "/assets/copy" then
                assert(body.sourceId == "old" and body.targetId == "new")
                return {}
            end
            assert(method == "PATCH" and path == "/albums/album" and body.albumThumbnailAssetId == "new")
            patched = true
            return {}
        end,
    }, ImmichAPI)
    assert(api:copyAssetMetadata("old", "new") and patched)
end)
print("Passed " .. count .. " regression tests")
