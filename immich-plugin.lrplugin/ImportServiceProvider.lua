require("ImmichAPI")

-- Constants
local TITLES = {
    DOWNLOAD_PROGRESS = "Downloading album assets...",
    ERROR_NO_ALBUMS = "Failed to load album assets.",
}

-- Fetch albums from Immich
local function getImmichAlbums()
    local immichAPI = ImmichAPI:new(prefs.url, prefs.apiKey)
    return immichAPI:getAlbumsWODate()
end

-- File name that is safe on Windows and macOS and not yet used in this import:
-- two assets of an album may share an original file name (e.g. IMG_0001.JPG from
-- two cameras), and the second download must not overwrite the first.
local function uniqueFileName(usedNames, name, fallback)
    name = tostring(name or "")
    name = name:gsub('[%c\\/:%*%?"<>|]', "_")
    if name == "" or name == "." or name == ".." then
        name = tostring(fallback)
    end
    local candidate = name
    local extension = LrPathUtils.extension(name)
    local base = LrPathUtils.removeExtension(name)
    local n = 1
    while usedNames[string.lower(candidate)] do
        n = n + 1
        candidate = base .. "-" .. n .. ((extension ~= "" and ("." .. extension)) or "")
    end
    usedNames[string.lower(candidate)] = true
    return candidate
end

local function downloadAlbumAssets(immichAPI, albumId, myPath)
    local albumAssets = immichAPI:getAlbumAssets(albumId)

    if not albumAssets or #albumAssets == 0 then
        LrDialogs.message("Error", TITLES.ERROR_NO_ALBUMS, "critical")
        return false
    end

    local progressScope = LrProgressScope({
        title = TITLES.DOWNLOAD_PROGRESS,
        caption = "Starting...",
    })

    local completedTasks = 0
    local totalTasks = #albumAssets
    local downloaded = 0
    local failures = {}
    local usedNames = {}

    local function downloadOne(assetId, fileName)
        local ok, reason = immichAPI:downloadAssetToFile(assetId, LrPathUtils.child(myPath, fileName))
        if ok then
            downloaded = downloaded + 1
        else
            table.insert(failures, fileName .. ": " .. tostring(reason))
        end
    end

    local function downloadTask(asset)
        if progressScope:isCanceled() then
            return
        end
        downloadOne(asset.id, uniqueFileName(usedNames, asset.originalFileName, asset.id))

        -- One asset lookup covers both the live photo check and the video's file name.
        local info = immichAPI:getAssetInfo(asset.id)
        local videoId = info and info.livePhotoVideoId
        if not Util.nilOrEmpty(videoId) and not progressScope:isCanceled() then
            local videoInfo = immichAPI:getAssetInfo(videoId)
            local videoName = videoInfo and videoInfo.originalFileName
            downloadOne(videoId, uniqueFileName(usedNames, videoName, videoId))
        end
    end

    local queue = {}
    for _, asset in ipairs(albumAssets) do
        table.insert(queue, function()
            -- A failing download must never stop the counter, or the batch loop below
            -- would wait forever.
            local ok, err = LrTasks.pcall(downloadTask, asset)
            if not ok then
                table.insert(failures, tostring(asset.originalFileName or asset.id) .. ": " .. tostring(err))
            end
            completedTasks = completedTasks + 1
            progressScope:setPortionComplete(completedTasks, totalTasks)
            progressScope:setCaption(
                string.format(
                    "Downloading %s (%d of %d)",
                    asset.originalFileName or "asset",
                    completedTasks,
                    totalTasks
                )
            )
        end)
    end

    -- Execute tasks in batches to avoid overwhelming the system.
    -- Batch size is configurable; default to 2 if preference not set or invalid.
    local batchSize = tonumber(prefs.importBatchSize)
    if not batchSize or batchSize < 1 then
        batchSize = 2
    end
    while #queue > 0 do
        local started = 0
        while started < batchSize and #queue > 0 do
            LrTasks.startAsyncTask(table.remove(queue, 1))
            started = started + 1
        end
        -- Wait for the batch to complete
        while completedTasks < totalTasks - #queue do
            LrTasks.sleep(0.1)
        end
    end

    local canceled = progressScope:isCanceled()
    progressScope:done()

    if #failures > 0 then
        local shown = {}
        for i = 1, math.min(#failures, 10) do
            shown[i] = failures[i]
        end
        if #failures > 10 then
            shown[#shown + 1] = string.format("... and %d more (see log)", #failures - 10)
        end
        for _, failure in ipairs(failures) do
            log:error("Import download failed: " .. failure)
        end
        LrDialogs.message(
            string.format("%d of %d downloads failed", #failures, downloaded + #failures),
            table.concat(shown, "\n"),
            "warning"
        )
    end
    return downloaded > 0 and not canceled
end

-- Function to get the album title by albumId
local function getAlbumTitleById(albums, albumId)
    if albums then
        for _, album in ipairs(albums) do
            if album.value == albumId then
                return album.title
            end
        end
    end
    return nil -- Return nil if no matching album is found
end

-- Main function to load album photos
local function loadAlbumPhotos(albumId, albumTitle)
    LrTasks.startAsyncTask(function()
        local immichAPI = ImmichAPI:new(prefs.url, prefs.apiKey)
        local catalog = LrApplication.activeCatalog()

        -- Create parent directory first. Fix for #66
        local importDirectory = prefs.importPath
        if not LrFileUtils.exists(importDirectory) then
            LrFileUtils.createDirectory(importDirectory)
        end

        local myPath = LrPathUtils.child(importDirectory, albumTitle)
        if not LrFileUtils.exists(myPath) then
            LrFileUtils.createDirectory(myPath)
        end

        -- Download album assets, then import them into Lightroom
        if downloadAlbumAssets(immichAPI, albumId, myPath) then
            catalog:triggerImportUI(myPath)
        end
    end)
end

local function showConfigurationDialog()
    log:info("Opening Immich import configuration dialog")
    LrFunctionContext.callWithContext("showConfigurationDialog", function(context)
        -- Create the dialog UI
        local f = LrView.osFactory()
        local bind = LrView.bind
        local share = LrView.share
        local propertyTable = LrBinding.makePropertyTable(context)
        propertyTable.url = ""
        propertyTable.apiKey = ""
        propertyTable.importPath = ""
        propertyTable.importBatchSize = prefs.importBatchSize or 2
        propertyTable.importUseCurl = prefs.importUseCurl ~= false

        if prefs.url ~= nil then
            propertyTable.url = prefs.url
        end

        if prefs.apiKey ~= nil then
            propertyTable.apiKey = prefs.apiKey
        end

        if prefs.importPath ~= nil then
            propertyTable.importPath = prefs.importPath
        end

        local contents = f:column({
            bind_to_object = propertyTable,
            spacing = f:control_spacing(),
            f:row({
                f:static_text({
                    title = "URL:",
                    alignment = "right",
                    width = share("labelWidth"),
                }),
                f:edit_field({
                    value = bind("url"),
                    truncation = "middle",
                    immediate = false,
                    fill_horizontal = 1,
                    width_in_chars = 28,
                    validate = function(v, url)
                        local sanitizedURL = ImmichAPI:sanityCheckAndFixURL(url)
                        if sanitizedURL == false then
                            return false, url, "URL must not be empty. Example: https://demo.immich.app"
                        end
                        if sanitizedURL == nil then
                            return false, url, "Entered URL not valid.\nShould look like https://demo.immich.app"
                        end
                        if
                            sanitizedURL == url or (type(url) == "string" and sanitizedURL == url:match("^%s*(.-)%s*$"))
                        then
                            return true, sanitizedURL, ""
                        end
                        LrDialogs.message("Entered URL was autocorrected to " .. sanitizedURL)
                        return true, sanitizedURL, ""
                    end,
                }),
                f:push_button({
                    title = "Test connection",
                    action = function(button)
                        LrTasks.startAsyncTask(function()
                            local _, message = ImmichAPI.testConnection(propertyTable.url, propertyTable.apiKey)
                            LrDialogs.message(message)
                        end)
                    end,
                }),
            }),

            f:row({
                f:static_text({
                    title = "API Key:",
                    alignment = "right",
                    width = share("labelWidth"),
                    visible = bind("hasNoError"),
                }),
                f:password_field({
                    value = bind("apiKey"),
                    truncation = "middle",
                    immediate = true,
                    fill_horizontal = 1,
                    width_in_chars = 28,
                }),
            }),

            f:row({
                f:static_text({
                    title = "Import Path:",
                    alignment = "right",
                    width = share("labelWidth"),
                }),
                f:edit_field({
                    value = bind("importPath"),
                    truncation = "middle",
                    immediate = false,
                    fill_horizontal = 1,
                    width_in_chars = 28,
                    validate = function(v, path)
                        if path and path ~= "" then
                            if LrFileUtils.exists(path) then
                                return true, path, ""
                            else
                                return false, path, "Selected path does not exist"
                            end
                        end
                        return true, path, ""
                    end,
                }),
                f:push_button({
                    title = "Browse...",
                    action = function(button)
                        local directory = LrDialogs.runOpenPanel({
                            title = "Choose Import Directory",
                            prompt = "Select",
                            canChooseFiles = false,
                            canChooseDirectories = true,
                            canCreateDirectories = true,
                            allowsMultipleSelection = false,
                        })
                        if directory and directory[1] then
                            log:info("User selected import path: " .. directory[1])
                            propertyTable.importPath = directory[1]
                        else
                            log:info("User cancelled folder selection")
                        end
                    end,
                }),
            }),

            f:row({
                f:static_text({
                    title = "Import Batch Size:",
                    alignment = "right",
                    width = share("labelWidth"),
                }),
                f:edit_field({
                    value = bind("importBatchSize"),
                    width_in_chars = 5,
                    immediate = false,
                    validate = function(_, value)
                        local n = tonumber(value)
                        if not n or n < 1 then
                            return false, value, "Batch size must be a positive integer (>= 1)."
                        end
                        return true, tostring(math.floor(n + 0.5)), ""
                    end,
                }),
            }),

            f:row({
                f:static_text({
                    title = "",
                    width = share("labelWidth"),
                }),
                f:checkbox({
                    title = "Download with the system curl (much faster for large files)",
                    value = bind("importUseCurl"),
                    tooltip = "Streams originals straight to disk instead of through Lightroom's HTTP client. "
                        .. "Falls back to Lightroom's HTTP client automatically if curl is missing or fails.",
                }),
            }),
        })

        -- Show the dialog
        local result = LrDialogs.presentModalDialog({
            title = "Immich import configuration",
            contents = contents,
            actionVerb = "Save",
            resizable_width = true,
        })

        -- Handle dialog result
        if result == "ok" then
            log:info("User clicked Save on configuration dialog")
            LrTasks.startAsyncTask(function()
                log:info("Testing connection to: " .. propertyTable.url)
                local immich = ImmichAPI:new(propertyTable.url, propertyTable.apiKey)
                if immich:checkConnectivity() then
                    log:info("Connection successful, saving configuration:")
                    log:info("  URL: " .. propertyTable.url)
                    log:info("  Import Path: " .. propertyTable.importPath)
                    prefs.url = propertyTable.url
                    prefs.apiKey = propertyTable.apiKey
                    prefs.importPath = propertyTable.importPath
                    prefs.importBatchSize = tonumber(propertyTable.importBatchSize) or 2
                    prefs.importUseCurl = propertyTable.importUseCurl == true
                    log:info("Configuration saved successfully")
                else
                    log:error("Connection test failed for URL: " .. propertyTable.url)
                    ErrorHandler.handleError(
                        "Invalid import configuration. Settings haven't been saved.",
                        "Invalid import configuration, settings not saved to preferences."
                    )
                end
            end)
        else
            log:info("User cancelled configuration dialog")
        end
    end)
end

-- Exported functions
return {
    getImmichAlbums = getImmichAlbums,
    loadAlbumPhotos = loadAlbumPhotos,
    getAlbumTitleById = getAlbumTitleById,
    showConfigurationDialog = showConfigurationDialog,
}
