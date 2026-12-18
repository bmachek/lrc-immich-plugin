-- Licensed under the GNU General Public License v3.0 (GPL-3.0).
-- See the LICENSE file in the repository root for details.

--[[
    Streams downloads straight to disk with the operating system's curl.

    LrHttp.get returns the complete response body as a Lua string before it can be
    written to disk. For large RAW files and videos that is very slow, on Windows by
    more than an order of magnitude (#162). Windows 10+ and macOS ship a curl binary,
    so it is used when present; callers fall back to LrHttp when it is not or fails.

    The API key is written to a temporary curl config file instead of the command line,
    where other local processes could read it, and the file is removed afterwards.
]]

local M = {}

local function exists(path)
    return path ~= nil and LrFileUtils.exists(path) == "file"
end

-- Absolute path of the system curl, or nil.
function M.executable()
    if WIN_ENV then
        local systemRoot = (os.getenv and os.getenv("SystemRoot")) or "C:\\Windows"
        local path = systemRoot .. "\\System32\\curl.exe"
        if exists(path) then
            return path
        end
        return nil
    end
    for _, path in ipairs({ "/usr/bin/curl", "/opt/homebrew/bin/curl", "/usr/local/bin/curl" }) do
        if exists(path) then
            return path
        end
    end
    return nil
end

-- Quote a value for a curl config file (double quotes, backslash escapes).
local function configValue(value)
    value = tostring(value):gsub("[\r\n]", "")
    return '"' .. value:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

function M.configText(url, apiKey, outputPath)
    return table.concat({
        "url = " .. configValue(url),
        "output = " .. configValue(outputPath),
        "header = " .. configValue("x-api-key: " .. apiKey),
        "header = " .. configValue("Accept: application/octet-stream"),
        -- Non-2xx responses must fail instead of saving an error page as the photo.
        "fail",
        "silent",
        "show-error",
        "connect-timeout = 30",
        -- Abort a stalled transfer, but never a slow one that still makes progress.
        "speed-limit = 1",
        "speed-time = 120",
    }, "\n") .. "\n"
end

-- Command line for LrTasks.execute. -q must come first: it stops curl from reading
-- the user's .curlrc, which could change the request.
function M.command(curl, configPath, errorPath)
    local cmd = '"' .. curl .. '" -q --config "' .. configPath .. '" 2>"' .. errorPath .. '"'
    if WIN_ENV then
        -- cmd.exe strips the outermost pair of quotes of the command line.
        cmd = '"' .. cmd .. '"'
    end
    return cmd
end

local function readSmallFile(path)
    local f = io.open(path, "rb")
    if not f then
        return ""
    end
    local text = f:read("*a") or ""
    f:close()
    return (text:gsub("%s+$", ""))
end

local function tempPath(suffix)
    return LrPathUtils.child(
        LrPathUtils.getStandardFilePath("temp"),
        "immich-download-" .. import("LrUUID").generateUUID() .. suffix
    )
end

-- Download url to outputPath. Returns true, or false and a reason. The file is
-- written next to outputPath first and only moved into place when complete, so an
-- interrupted transfer never leaves a truncated photo behind for Lightroom to import.
function M.download(url, apiKey, outputPath)
    local curl = M.executable()
    if not curl then
        return false, "curl not available"
    end

    local partPath = outputPath .. ".part"
    local configPath = tempPath(".cfg")
    local errorPath = tempPath(".err")

    local f, openErr = io.open(configPath, "wb")
    if not f then
        return false, "cannot write curl config: " .. tostring(openErr)
    end
    f:write(M.configText(url, apiKey, partPath))
    f:close()

    local ok, exitCode = LrTasks.pcall(LrTasks.execute, M.command(curl, configPath, errorPath))
    LrFileUtils.delete(configPath)
    local stderr = readSmallFile(errorPath)
    LrFileUtils.delete(errorPath)

    if not ok or exitCode ~= 0 then
        if LrFileUtils.exists(partPath) then
            LrFileUtils.delete(partPath)
        end
        local reason = "curl exit code " .. tostring(ok and exitCode or "?")
        if not ok then
            reason = "curl could not be started: " .. tostring(exitCode)
        end
        if stderr ~= "" then
            reason = reason .. ": " .. stderr
        end
        return false, reason
    end

    local attributes = LrFileUtils.fileAttributes(partPath)
    if not attributes or not attributes.fileSize or attributes.fileSize == 0 then
        LrFileUtils.delete(partPath)
        return false, "curl produced no data"
    end

    if LrFileUtils.exists(outputPath) then
        LrFileUtils.delete(outputPath)
    end
    local moved = LrFileUtils.move(partPath, outputPath)
    if moved == false or not LrFileUtils.exists(outputPath) then
        LrFileUtils.delete(partPath)
        return false, "cannot move download into place"
    end
    return true
end

return M
