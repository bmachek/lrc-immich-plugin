# lrc-immich-plugin
[![Github All Releases](https://img.shields.io/github/downloads/bmachek/lrc-immich-plugin/total.svg)]()
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

[![ko-fi](https://ko-fi.com/img/githubbutton_sm.svg)](https://ko-fi.com/W7X2240HF4)

Lightroom Classic plug‑in to upload and download photos between Lightroom Classic and an Immich server using the Immich API.  
Provides both **Export** and **Publish Services**, plus tools to **import assets from Immich back into Lightroom**.

## Help wanted
Currently, I am looking for co-maintainers, since I've got too many projects at the moment.

---

## Features

- **Export to Immich**
  - Send selected photos from Lightroom Classic directly to your Immich server.
  - Uses the Immich API, so uploads go straight into your Immich library.

- **Publish Service integration**
  - Create a Lightroom Publish Service backed by Immich.
  - Keep Lightroom collections and Immich albums aligned via publish operations.

- **Import from Immich**
  - Download assets from Immich albums into a local folder.
  - Import those files into your Lightroom catalog for editing and management.
  - Originals are streamed straight to disk with the system `curl` (built into Windows 10+
    and macOS), which is much faster for large RAW files and videos than Lightroom's HTTP
    client. The plugin falls back to Lightroom's client automatically; the option can be
    turned off in *Immich import configuration*.

- **Safe upload handling**
  - Uses temporary files and cleans them up after uploads.
  - Skips failed renders and continues with the rest of the queue.

- **Updates from GitHub**
  - Checks for a new release once a day when Lightroom Classic starts, and on demand from the
    Plug-in Manager, then installs it in place after you confirm.

---

## Optional authoritative Lightroom synchronization

In **Plug-in Manager → Lightroom as source of truth**, these options are off by default:

- **Synchronize ALL Lightroom keywords and their hierarchy** includes keywords and parent groups
  whose *Include on Export* setting is disabled. Uploads carry an XMP sidecar containing full
  keyword paths; an API reconciliation removes obsolete assignments after ingest/replacement.
  Existing video keyword behavior remains unchanged when this option is off.
- **Mirror the entire catalog tag list** additionally creates all catalog groups (including unused
  groups) and deletes **every tag in the authenticated Immich account that is absent from the
  current catalog**. Use only with a dedicated Immich account and one authoritative catalog.
  Tags created manually or by other importers are not preserved in this mode.
- **Share one primary image across this plugin's publish services** uses one primary asset for a
  Lightroom photo across participating services targeting the same server and authenticated
  owner. The most recently published rendition replaces that shared image in all its albums.
  Leave this off to retain separate watermarked/full-resolution service versions. Publish each
  participating service once to register its destination; unknown destinations are not shared.
  Original/secondary stack uploads and different Lightroom virtual copies remain distinct.

Synchronization runs during export/publish, not continuously. Asset and keyword caches are
scoped to the catalog, server and authenticated owner. Incomplete API operations are reported
as publication failures. Full keyword sync works with regular (non-admin) accounts; the API key
needs the `asset.read` and `tag.*` permissions (`tag.create`, `tag.read`, `tag.delete`,
`tag.asset`). Keywords containing `/` are rejected because Immich uses that character as the
hierarchy separator.

This does not heuristically merge existing duplicates or modify originals on disk. Before
turning on account-wide tag mirroring, make a backup and confirm that the catalog is the
intended source of truth for that Immich account.

## Development checks

Run the offline regression suite from the repository root:

```sh
lua5.1 tests/run.lua
stylua --check immich-plugin.lrplugin
luacheck immich-plugin.lrplugin
```

The tests use mocked Lightroom SDK/Immich calls and require no account or image data.
The pull-request workflow runs the Lua suite alongside formatting and lint checks.

---

## Screenshot

![Publish Service settings](docs/screenshots/publisher.png)

---

## Quick facts

- **Platform**: Lightroom Classic (macOS and Windows).
- **Target**: Any reachable Immich server.
- **Use cases**:
  - Keep Immich in sync as your off‑site library.
  - Publish curated albums from Lightroom to Immich.
  - Pull selected Immich albums back into Lightroom for editing.

---

## Documentation

All setup and usage details live in the **GitHub Wiki**:

- **Getting Started / Installation**
- **Configuration & API Key permissions**
- **Export & Publish workflows**
- **Import from Immich**
- **Advanced options (batch size, performance, etc.)**
- **Troubleshooting & FAQ**

You can find the Wiki from the repository home page under the **Wiki** tab.

---

## Credits

- **All contributors** to this project.
- [Jeffrey Friedl for `JSON.lua`](http://regex.info/blog/lua/json)
- [Enrique García Cota for `inspect.lua`](https://github.com/kikito/inspect.lua)
- [Min Idzelis for giving ideas with his Immich Plug‑in](https://github.com/midzelis/mi.Immich.Publisher)

---

## Star History

[![Star History Chart](https://star-history.dera.page/svg?repos=bmachek/lrc-immich-plugin&type=Date)](https://star-history.dera.page/#bmachek/lrc-immich-plugin&Date)

---

## License

Licensed under the [GNU General Public License v3.0](LICENSE).
