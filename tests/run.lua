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
        -- Admin-only and deprecated; tag sync must work with a non-admin API key (#160).
        assert(path ~= "/jobs", "Tag sync must not use the admin-only job queue status")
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
test("catalog mirror completes with a non-admin key and settles re-created tags", function()
    catalog = baseCatalog()
    prefs.fullKeywordSync = true
    prefs.mirrorCatalogTags = true
    local api, state = tagAPI()
    -- Concurrent ingest elsewhere re-creates an obsolete tag once after its deletion.
    local recreated = false
    local get = api.doGetRequest
    api.doGetRequest = function(self, path)
        if path == "/tags" and not state.old and not recreated then
            recreated = true
            state.old = { id = "old", value = "flat" }
        end
        return get(self, path)
    end
    assert(TagSync.finishPublish(api, {}, {}))
    assert(recreated and not state.old and state.keep)
end)
test("catalog mirror reports tags that never settle", function()
    catalog = baseCatalog()
    local api, state = tagAPI()
    local get = api.doGetRequest
    api.doGetRequest = function(self, path)
        state.old = { id = "old", value = "flat" }
        return get(self, path)
    end
    local ok, err = pcall(TagSync.mirrorCatalog, api)
    assert(not ok and tostring(err):find("kept changing"))
end)
test("failed completion releases its lock and reports the error", function()
    catalog = baseCatalog()
    prefs.fullKeywordSync = true
    prefs.mirrorCatalogTags = true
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
                assert(catalog.hasWriteAccess, "must be called from within a withWriteAccessDo block")
                self.id = v
            end,
            setRemoteUrl = function(self, v)
                assert(catalog.hasWriteAccess, "must be called from within a withWriteAccessDo block")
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
    -- As in Lightroom, private write access does not cover published-photo records (#166).
    catalog.withPrivateWriteAccessDo = function(_, fn)
        fn()
    end
    catalog.withWriteAccessDo = function(self, name, fn)
        assert(type(name) == "string" and type(fn) == "function")
        self.hasWriteAccess = true
        fn()
        self.hasWriteAccess = false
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
    catalog.withWriteAccessDo = function() end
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

-- A minimal Immich server behind LrHttp. routes[method .. " " .. path] returns
-- (decoded body, status); unknown routes answer 404.
local function fakeServer(version, routes)
    JSON = require("JSON")
    ErrorHandler = { handleError = function() end }
    local server = { calls = {} }
    local function answer(method, url, body)
        local path = url:gsub("^https://server/api", "")
        server.calls[#server.calls + 1] = method .. " " .. path
        if path == "/server/version" then
            if not version then
                return "", { status = 500 }
            end
            return JSON:encode(version), { status = 200 }
        end
        if path == "/users/me" then
            return '{"id":"owner"}', { status = 200 }
        end
        local handler = routes[method .. " " .. path]
        if not handler then
            return '{"message":"Not found"}', { status = 404 }
        end
        local decodedBody = body and body ~= "" and JSON:decode(body) or nil
        local result, status = handler(decodedBody)
        return JSON:encode(result), { status = status or 200 }
    end
    LrHttp = {
        get = function(url)
            return answer("GET", url)
        end,
        post = function(url, body, _, method)
            return answer(method or "POST", url, body)
        end,
    }
    function server.count(prefix)
        local n = 0
        for _, call in ipairs(server.calls) do
            if call:sub(1, #prefix) == prefix then
                n = n + 1
            end
        end
        return n
    end
    return ImmichAPI:new("https://server", "key"), server
end

test("Immich 4 validation errors and legacy error messages are both readable", function()
    local v4 = { message = "Bad Request", errors = { { path = { "filter", "albumIds" }, message = "Invalid uuid" } } }
    assert(ImmichAPI.describeErrorBody(v4) == "filter.albumIds: Invalid uuid")
    assert(ImmichAPI.describeErrorBody({ message = { "a", "b" } }) == "a, b")
    assert(ImmichAPI.describeErrorBody({ message = "Not found" }) == "Not found")
    assert(ImmichAPI.describeErrorBody("oops") == nil)
end)
test("server version gates request forms and unknown versions use legacy forms", function()
    local api = fakeServer({ major = 4, minor = 0, patch = 0 }, {})
    assert(api:serverAtLeast(3, 2) and api:serverAtLeast(4, 0) and not api:serverAtLeast(4, 1))
    assert(ImmichAPI.formatVersion(api:getServerVersion()) == "v4.0.0")
    api = fakeServer(nil, {})
    assert(not api:serverAtLeast(3, 0) and api:getServerVersion() == nil)
end)
test("asset updates use PATCH on Immich 3+ and PUT on older servers", function()
    local seen
    local routes = {
        ["PATCH /assets"] = function(body)
            seen = "PATCH " .. body.visibility
            return {}
        end,
        ["PUT /assets/a1"] = function(body)
            seen = "PUT " .. body.dateTimeOriginal
            return {}
        end,
    }
    local api = fakeServer({ major = 4, minor = 0, patch = 0 }, routes)
    assert(api:setAssetVisibility("a1", "locked") and seen == "PATCH locked")
    api = fakeServer({ major = 2, minor = 5, patch = 0 }, routes)
    assert(api:setAssetDate("a1", "2026-01-01T00:00:00Z") and seen == "PUT 2026-01-01T00:00:00Z")
    -- A server that does not route the chosen method gets the other one.
    api = fakeServer({ major = 2, minor = 5, patch = 0 }, routes)
    assert(api:setAssetVisibility("a1", "archive") and seen == "PATCH archive")
end)
test("album assets page with cursors on Immich 3.2+ and with page numbers before", function()
    local routes = {
        ["POST /search/metadata"] = function(body)
            if body.filter then
                assert(body.filter.albumIds.any[1] == "album" and not body.page and not body.albumIds)
                if not body.cursor then
                    return { assets = { items = { { id = "1", originalFileName = "a.jpg" } }, nextCursor = "c2" } }
                end
                assert(body.cursor == "c2")
                return { assets = { items = { { id = "2", originalFileName = "b.jpg" } } } }
            end
            assert(body.albumIds[1] == "album" and body.page)
            if body.page == 1 then
                return { assets = { items = { { id = "1" } }, nextPage = "2" } }
            end
            return { assets = { items = { { id = "2" } } } }
        end,
    }
    local api, server = fakeServer({ major = 4, minor = 0, patch = 0 }, routes)
    local assets = api:getAlbumAssets("album")
    assert(#assets == 2 and assets[2].originalFileName == "b.jpg" and server.count("POST /search") == 2)
    local ids = api:getAlbumAssetIds("album")
    assert(#ids == 2 and ids[1] == "1")
    api = fakeServer({ major = 3, minor = 1, patch = 0 }, routes)
    assert(#api:getAlbumAssets("album") == 2)
end)
test("album assets fall back to the legacy search form when the structured one is rejected", function()
    local routes = {
        ["POST /search/metadata"] = function(body)
            if body.filter then
                return { message = "Bad Request" }, 400
            end
            return { assets = { items = { { id = "1" } } } }
        end,
    }
    local api = fakeServer({ major = 3, minor = 2, patch = 0 }, routes)
    assert(#api:getAlbumAssets("album") == 1)
end)
test("album membership check keeps assets when in doubt", function()
    local albums = {}
    local api = fakeServer({ major = 4, minor = 0, patch = 0 }, {
        ["GET /albums?assetId=free"] = function()
            return albums
        end,
        ["GET /albums?assetId=member"] = function()
            return { { id = "x" } }
        end,
    })
    assert(api:checkIfAssetIsInAnAlbum("free") == false)
    assert(api:checkIfAssetIsInAnAlbum("member") == true)
    assert(api:checkIfAssetIsInAnAlbum("unknown") == true, "a failed lookup must not allow deletion")
end)
test("connectivity is verified once per URL and API key, not before every request", function()
    local api, server = fakeServer({ major = 4, minor = 0, patch = 0 }, {
        ["GET /assets/a"] = function()
            return { id = "a" }
        end,
    })
    api:doGetRequest("/assets/a")
    api:doGetRequest("/assets/a")
    assert(server.count("GET /users/me") == 1)
    api:setApiKey("other")
    api:doGetRequest("/assets/a")
    assert(server.count("GET /users/me") == 2)
end)
test("curl downloads keep the API key off the command line and quote paths", function()
    local Curl = require("CurlDownload")
    local cfg = Curl.configText("https://server/api/assets/1/original", 'k"ey', 'C:\\Users\\Jo "J"\\a.ARW.part')
    assert(cfg:find('header = "x-api-key: k\\"ey"', 1, true))
    assert(cfg:find('output = "C:\\\\Users\\\\Jo \\"J\\"\\\\a.ARW.part"', 1, true))
    assert(cfg:find("\nfail\n", 1, true))
    local cmd = Curl.command("/usr/bin/curl", "/tmp/x.cfg", "/tmp/x.err")
    assert(cmd == '"/usr/bin/curl" -q --config "/tmp/x.cfg" 2>"/tmp/x.err"' and not cmd:find("k", 1, true))
end)
test("updater reads Info.lua, picks the release ZIP and quotes the tar command", function()
    local Updater = require("Updater")
    local file = assert(io.open("immich-plugin.lrplugin/Info.lua"))
    local info = file:read("*a")
    file:close()
    assert(Updater.infoField(info, "LrToolkitIdentifier") == _PLUGIN.id and Updater.infoVersion(info))
    local url = Updater.infoField(info, "LrPluginInfoURL")
    assert(url:match("github%.com/([^/]+/[^/]+)") == "bmachek/lrc-immich-plugin")
    local release = Updater.parseRelease({
        tag_name = "v4.10.0",
        html_url = "https://github.com/o/r/releases/tag/v4.10.0",
        body = "## What's Changed\r\n* Fix by @dev in https://github.com/o/r/pull/1\r\n\r\n"
            .. "**Full Changelog**: https://github.com/o/r/compare/v4.9.0...v4.10.0",
        assets = {
            { name = "notes.txt", browser_download_url = "https://n" },
            { name = "immich-plugin.lrplugin.zip", browser_download_url = "https://z" },
        },
    })
    assert(release.zipUrl == "https://z" and release.notes == "## What's Changed\n* Fix")
    assert(Updater.isNewer(release.version, Updater.parseVersion("4.9.3")))
    assert(not Updater.isNewer(Updater.parseVersion("v4.6"), Updater.parseVersion("4.6.0")))
    assert(Updater.parseRelease({ tag_name = "v4.7.0", assets = {} }) == nil)
    local cmd = Updater.extractCommand("/usr/bin/tar", "/tmp/a.zip", "/Users/Jo's $HOME")
    assert(cmd == [['/usr/bin/tar' -xf '/tmp/a.zip' -C '/Users/Jo'\''s $HOME']])
    WIN_ENV = true
    cmd = Updater.extractCommand("C:\\Windows\\System32\\tar.exe", "C:\\T\\a.zip", "D:\\LR Plugins\\.u")
    WIN_ENV = nil
    assert(cmd == [[""C:\Windows\System32\tar.exe" -xf "C:\T\a.zip" -C "D:\LR Plugins\.u""]])
end)
test("album import downloads every asset, de-duplicates names and survives failures", function()
    package.loaded.ImportServiceProvider = nil
    local Import = require("ImportServiceProvider")
    local downloadAlbumAssets = assert(upvalue(Import.loadAlbumPhotos, "downloadAlbumAssets"))
    LrTasks.startAsyncTask = function(fn)
        fn()
    end
    LrProgressScope = function()
        return {
            isCanceled = function()
                return false
            end,
            setPortionComplete = function() end,
            setCaption = function() end,
            done = function() end,
        }
    end
    LrPathUtils = {
        child = function(dir, leaf)
            return dir .. "/" .. leaf
        end,
        extension = function(name)
            return name:match("%.([^%.]+)$") or ""
        end,
        removeExtension = function(name)
            return (name:gsub("%.[^%.]+$", ""))
        end,
    }
    local dialog
    LrDialogs = {
        message = function(title)
            dialog = title
        end,
    }
    local written = {}
    local fake = {
        getAlbumAssets = function()
            return {
                { id = "1", originalFileName = "IMG_1.JPG" },
                { id = "2", originalFileName = "img_1.jpg" },
                { id = "3", originalFileName = "bad/name?.heic" },
                { id = "4", originalFileName = "boom.jpg" },
            }
        end,
        downloadAssetToFile = function(_, id, path)
            if id == "4" then
                error("network down")
            end
            written[#written + 1] = path
            return true
        end,
        getAssetInfo = function(_, id)
            if id == "3" then
                return { livePhotoVideoId = "3v" }
            elseif id == "3v" then
                return { originalFileName = "bad_name_.mov" }
            end
            return {}
        end,
    }
    assert(downloadAlbumAssets(fake, "album", "/import") == true)
    table.sort(written)
    local expected = { "/import/IMG_1.JPG", "/import/bad_name_.heic", "/import/bad_name_.mov", "/import/img_1-2.jpg" }
    for i, path in ipairs(expected) do
        assert(written[i] == path, tostring(written[i]) .. " ~= " .. path)
    end
    assert(dialog and dialog:find("1 of 5"), tostring(dialog))
end)
test("deleting a published collection trashes only assets nothing else uses (#157)", function()
    catalog = baseCatalog()
    local function pp(id)
        return {
            getRemoteId = function()
                return id
            end,
            getPhoto = function()
                return photo
            end,
        }
    end
    local deleting = {
        localIdentifier = 21,
        getPublishedPhotos = function()
            return { pp("solo"), pp("shared"), pp("album") }
        end,
        getCollectionInfoSummary = function()
            return { collectionSettings = { albumCreationStrategy = "collection" } }
        end,
    }
    local sibling = {
        localIdentifier = 22,
        getPublishedPhotos = function()
            return { pp("shared") }
        end,
    }
    local service = {
        localIdentifier = 1,
        getPluginId = function()
            return _PLUGIN.id
        end,
        getChildCollections = function()
            return { deleting, sibling }
        end,
        getChildCollectionSets = function()
            return {}
        end,
    }
    catalog.getPublishServices = function()
        return { service }
    end
    local calls = {}
    local fake = {
        checkConnectivity = function()
            return true
        end,
        checkIfAlbumExists = function()
            return true
        end,
        deleteAlbum = function(_, id)
            calls.album = id
            return true
        end,
        checkIfAssetIsInAnAlbum = function(_, id)
            assert(calls.album, "the album must be deleted before membership is checked")
            return id == "album"
        end,
        deleteAssets = function(_, ids)
            calls.trashed = ids
            return calls.fail ~= true
        end,
    }
    local new = ImmichAPI.new
    ImmichAPI.new = function()
        return fake
    end
    LrProgressScope = function()
        return { setPortionComplete = function() end, done = function() end }
    end
    local message
    LrDialogs = {
        message = function(title)
            message = title
        end,
    }
    local info = {
        remoteId = "alb",
        name = "c",
        publishedCollection = deleting,
        photoIds = { "solo", "shared", "album" },
    }
    local ok, err = pcall(PublishTask.deletePublishedCollection, { url = "u", apiKey = "k" }, info)
    assert(ok, err)
    assert(calls.album == "alb" and #calls.trashed == 1 and calls.trashed[1] == "solo" and message)
    calls = { fail = true }
    ok = pcall(PublishTask.deletePublishedCollection, { url = "u", apiKey = "k" }, info)
    ImmichAPI.new = new
    assert(not ok, "a failed trash request must be reported so Lightroom can revert")
end)
print("Passed " .. count .. " regression tests")
