require("ImmichAPI")
local Updater = require("Updater")

PluginInfoDialogSections = {}

function PluginInfoDialogSections.startDialog(propertyTable)
    if prefs.logging == nil then
        prefs.logging = false
    end
    propertyTable.logging = prefs.logging
    propertyTable.fullKeywordSync = prefs.fullKeywordSync == true
    propertyTable.mirrorCatalogTags = prefs.mirrorCatalogTags == true
    propertyTable.sharePrimaryAcrossServices = prefs.sharePrimaryAcrossServices == true
    propertyTable.checkForUpdates = prefs.checkForUpdates ~= false
    propertyTable.updateStatus = ""
end

function PluginInfoDialogSections.sectionsForBottomOfDialog(f, propertyTable)
    local bind = LrView.bind

    return {
        {
            bind_to_object = propertyTable,
            title = "Immich Plugin Updates",
            f:checkbox({
                title = "Check for updates when Lightroom Classic starts",
                value = bind("checkForUpdates"),
            }),
            f:row({
                spacing = f:control_spacing(),
                f:push_button({
                    title = "Check for updates now",
                    action = function()
                        LrTasks.startAsyncTask(function()
                            Updater.checkNow(propertyTable)
                        end)
                    end,
                }),
                f:static_text({
                    title = bind("updateStatus"),
                    fill_horizontal = 1,
                }),
            }),
        },
        {
            bind_to_object = propertyTable,
            title = "Lightroom as source of truth",
            f:checkbox({
                title = "Synchronize ALL Lightroom keywords and their hierarchy",
                value = bind("fullKeywordSync"),
            }),
            f:static_text({ title = "Includes export-excluded keywords; replaces tags on tracked assets." }),
            f:checkbox({
                title = "Mirror the entire catalog tag list (dedicated Immich account only)",
                value = bind("mirrorCatalogTags"),
                enabled = bind("fullKeywordSync"),
            }),
            f:static_text({
                title = "Deletes every Immich tag absent from this catalog, including manually created tags.",
            }),
            f:checkbox({
                title = "Share one primary image across this plugin's publish services",
                value = bind("sharePrimaryAcrossServices"),
            }),
            f:static_text({ title = "The last published rendition replaces the shared image in all its albums." }),
        },

        {
            bind_to_object = propertyTable,

            title = "Immich Plugin Logging",
            f:row({
                f:static_text({
                    title = Util.getLogfilePath(),
                }),
            }),
            f:row({
                spacing = f:control_spacing(),
                f:checkbox({
                    title = "Enable debug logging",
                    value = bind("logging"),
                }),
                f:push_button({
                    title = "Show logfile",
                    action = function(button)
                        LrShell.revealInShell(Util.getLogfilePath())
                    end,
                }),
            }),
        },
        {
            bind_to_object = propertyTable,

            title = "Immich Plugin Dialogs",
            f:row({
                spacing = f:control_spacing(),
                f:push_button({
                    title = "Reset delete behavior prompt",
                    action = function()
                        LrDialogs.resetDoNotShowFlag("immichDeletePhotosTrashBehavior")
                        LrDialogs.message("The delete behavior prompt will be shown again on the next publish.")
                    end,
                }),
            }),
        },
    }
end

function PluginInfoDialogSections.endDialog(propertyTable)
    prefs.checkForUpdates = propertyTable.checkForUpdates
    prefs.fullKeywordSync = propertyTable.fullKeywordSync
    prefs.mirrorCatalogTags = propertyTable.mirrorCatalogTags
    prefs.sharePrimaryAcrossServices = propertyTable.sharePrimaryAcrossServices
    prefs.logging = propertyTable.logging
    if propertyTable.logging then
        log:enable("logfile")
    else
        log:disable()
    end
end
