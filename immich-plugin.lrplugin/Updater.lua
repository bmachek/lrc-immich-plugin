-- Licensed under the GNU General Public License v3.0 (GPL-3.0).
-- See the LICENSE file in the repository root for details.

local M = {}

local CHECK_INTERVAL_SECONDS = 24 * 60 * 60
local STARTUP_DELAY_SECONDS = 10
local NOTES_MAX_LENGTH = 800

local function readInfo(pluginPath)
    local path = LrPathUtils.child(pluginPath, "Info.lua")
    if LrFileUtils.exists(path) == "file" then
        return LrFileUtils.readFile(path)
    end
end

function M.parseVersion(tag)
    local major, minor, revision = tostring(tag or ""):match("^v?(%d+)%.(%d+)%.?(%d*)")
    if major then
        return { major = tonumber(major), minor = tonumber(minor), revision = tonumber(revision) or 0 }
    end
end

function M.infoVersion(infoText)
    local major, minor, revision = tostring(infoText or ""):match(
        "VERSION%s*=%s*{%s*major%s*=%s*(%d+)%s*,%s*minor%s*=%s*(%d+)%s*,%s*revision%s*=%s*(%d+)"
    )
    if major then
        return M.parseVersion(major .. "." .. minor .. "." .. revision)
    end
end

function M.infoField(infoText, field)
    return tostring(infoText or ""):match(field .. '%s*=%s*"([^"]*)"')
end

function M.versionString(version)
    return string.format("%d.%d.%d", version.major, version.minor, version.revision)
end

function M.isNewer(candidate, current)
    for _, part in ipairs({ "major", "minor", "revision" }) do
        if candidate[part] ~= current[part] then
            return candidate[part] > current[part]
        end
    end
    return false
end

function M.releaseNotes(body)
    local notes = tostring(body or ""):gsub("\r", ""):gsub(" by @%S+ in https?://%S+", "")
    notes = notes:gsub("%*%*Full Changelog%*%*:%s*%S+", ""):match("^%s*(.-)%s*$")
    if #notes > NOTES_MAX_LENGTH then
        local cut = notes:sub(1, NOTES_MAX_LENGTH)
        notes = (cut:match("^(.*)\n") or cut) .. "\n..."
    end
    return notes
end

function M.parseRelease(data)
    local version = type(data) == "table" and M.parseVersion(data.tag_name)
    if not version then
        return nil
    end
    for _, asset in ipairs(data.assets or {}) do
        if tostring(asset.name):lower():match("%.zip$") and asset.browser_download_url then
            return {
                version = version,
                zipUrl = asset.browser_download_url,
                pageUrl = data.html_url,
                notes = M.releaseNotes(data.body),
            }
        end
    end
end

local function quote(path)
    if WIN_ENV then
        return '"' .. path .. '"'
    end
    return "'" .. path:gsub("'", "'\\''") .. "'"
end

function M.extractCommand(tar, zipPath, destination)
    local cmd = quote(tar) .. " -xf " .. quote(zipPath) .. " -C " .. quote(destination)
    if WIN_ENV then
        cmd = '"' .. cmd .. '"'
    end
    return cmd
end

function M.tarExecutable()
    local path = "/usr/bin/tar"
    if WIN_ENV then
        local systemRoot = (os.getenv and os.getenv("SystemRoot")) or "C:\\Windows"
        path = systemRoot .. "\\System32\\tar.exe"
    end
    if LrFileUtils.exists(path) == "file" then
        return path
    end
end

local function fetchLatestRelease()
    local info = readInfo(_PLUGIN.path)
    local installed = M.infoVersion(info)
    local repository = tostring(M.infoField(info, "LrPluginInfoURL")):match("github%.com/([^/]+/[^/]+)")
    if not installed or not repository then
        return nil, "Info.lua names no version or GitHub repository."
    end
    local body, headers = LrHttp.get(
        "https://api.github.com/repos/" .. repository .. "/releases/latest",
        {
            { field = "Accept", value = "application/vnd.github+json" },
            { field = "User-Agent", value = _PLUGIN.id },
            { field = "Cache-Control", value = "no-cache" },
        },
        30
    )
    if not headers or headers.status ~= 200 then
        local status = headers and (headers.status or (headers.error and headers.error.name))
        return nil, "GitHub request failed (" .. tostring(status) .. ")."
    end
    local decoded, data = LrTasks.pcall(function()
        return JSON:decode(body)
    end)
    local release = decoded and M.parseRelease(data)
    if not release then
        return nil, "The latest release on GitHub has no plug-in ZIP."
    end
    release.installed = installed
    return release
end

local function writeFile(path, data)
    local file = io.open(path, "wb")
    if not file then
        return false
    end
    local written = file:write(data)
    file:close()
    return written ~= nil
end

local function stagedPlugin(staging)
    local pluginPath, info
    for entry in LrFileUtils.directoryEntries(staging) do
        if not pluginPath then
            info = readInfo(entry)
            pluginPath = info and entry
        end
    end
    return pluginPath, info
end

local function unpackAndSwap(release, tar, zipPath, staging, backup)
    local ran, exitCode = LrTasks.pcall(LrTasks.execute, M.extractCommand(tar, zipPath, staging))
    local newPath, newInfo = stagedPlugin(staging)
    local newVersion = M.infoVersion(newInfo)
    if not ran or exitCode ~= 0 or not newVersion then
        return false, "The downloaded update could not be unpacked."
    end
    if M.infoField(newInfo, "LrToolkitIdentifier") ~= _PLUGIN.id or not M.isNewer(newVersion, release.installed) then
        return false, "The downloaded package is not a newer version of this plug-in."
    end
    local moved, reason = LrFileUtils.move(_PLUGIN.path, backup)
    if not moved then
        return false, "The installed plug-in folder could not be moved: " .. tostring(reason)
    end
    moved, reason = LrFileUtils.move(newPath, _PLUGIN.path)
    if not moved then
        reason = "The new version could not be moved into place: " .. tostring(reason)
        if not LrFileUtils.move(backup, _PLUGIN.path) then
            reason = reason .. "\n\nThe previous version is in " .. backup
        end
        return false, reason
    end
    LrFileUtils.delete(backup)
    return true
end

function M.install(release)
    local parent = LrPathUtils.parent(_PLUGIN.path)
    if LrFileUtils.exists(LrPathUtils.child(parent, ".git")) then
        return false, "This copy of the plug-in runs from a Git checkout. Update it with git instead."
    end
    local tar = M.tarExecutable()
    if not tar then
        return false, "tar, which unpacks the update, was not found on this computer."
    end
    local data, headers = LrHttp.get(release.zipUrl, nil, 120)
    if not headers or headers.status ~= 200 or tostring(data):sub(1, 4) ~= "PK\3\4" then
        return false, "The update could not be downloaded from " .. release.zipUrl
    end
    local id = import("LrUUID").generateUUID()
    local zipPath = LrPathUtils.child(LrPathUtils.getStandardFilePath("temp"), "immich-plugin-" .. id .. ".zip")
    local staging = LrPathUtils.child(parent, ".immich-plugin-update-" .. id)
    LrFileUtils.createDirectory(staging)
    local ok, reason = false, "The update could not be written next to " .. _PLUGIN.path
    if writeFile(zipPath, data) and LrFileUtils.exists(staging) == "directory" then
        ok, reason = unpackAndSwap(release, tar, zipPath, staging, _PLUGIN.path .. ".previous-" .. id)
    end
    LrFileUtils.delete(zipPath)
    LrFileUtils.delete(staging)
    return ok, reason
end

local function installAndReport(release)
    local version = M.versionString(release.version)
    local progress = LrProgressScope({ title = "Updating the Immich plug-in to " .. version })
    local ran, installed, reason = LrTasks.pcall(M.install, release)
    progress:done()
    if ran and installed then
        LrDialogs.message("Immich plug-in " .. version .. " is installed", "Restart Lightroom Classic to use it.")
        return
    end
    local failure = tostring(ran and reason or installed)
    log:error("Plug-in update failed: " .. failure)
    local answer = LrDialogs.confirm(
        "The Immich plug-in update could not be installed",
        failure .. "\n\nYou can download it from the release page and install it manually.",
        "Open Release Page"
    )
    if answer == "ok" then
        LrShell.openUrlInBrowser(release.pageUrl)
    end
end

local function offer(release, atStartup)
    local version = M.versionString(release.version)
    local answer = LrDialogs.confirm(
        "Immich plug-in " .. version .. " is available",
        "Installed version: " .. M.versionString(release.installed) .. "\n\n" .. release.notes,
        "Install",
        "Later",
        atStartup and "Skip This Version" or nil
    )
    if answer == "ok" then
        installAndReport(release)
    elseif answer == "other" then
        prefs.skippedUpdateVersion = version
    end
end

function M.checkNow(propertyTable)
    propertyTable.updateStatus = "Checking..."
    local release, reason = fetchLatestRelease()
    if not release then
        propertyTable.updateStatus = reason
        return
    end
    if not M.isNewer(release.version, release.installed) then
        propertyTable.updateStatus = "Version " .. M.versionString(release.installed) .. " is the latest."
        return
    end
    propertyTable.updateStatus = "Version " .. M.versionString(release.version) .. " is available."
    offer(release, false)
end

function M.checkAtStartup()
    if prefs.checkForUpdates == false then
        return
    end
    LrTasks.startAsyncTask(function()
        if LrDate.currentTime() - (prefs.lastUpdateCheck or 0) < CHECK_INTERVAL_SECONDS then
            return
        end
        LrTasks.sleep(STARTUP_DELAY_SECONDS)
        local release, reason = fetchLatestRelease()
        if not release then
            log:warn("Update check failed: " .. tostring(reason))
            return
        end
        prefs.lastUpdateCheck = LrDate.currentTime()
        local version = M.versionString(release.version)
        if M.isNewer(release.version, release.installed) and prefs.skippedUpdateVersion ~= version then
            offer(release, true)
        end
    end)
end

return M
