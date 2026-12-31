# Control4 Driver Hub

A Control4 agent driver by THEORY that:

- **Runs an MCP server on the controller** (off by default, password protected, home network only, auto-off timer) so an AI assistant such as Claude can read driver logs, reports and state, and run actions the drivers allow.
- **Updates THEORY drivers from GitHub**: shows Current Version and Server Version (latest stable), offers any newer version in a dropdown, and can install stable releases automatically after a waiting period (critical releases right away).

## Install

1. Download the latest `driver_hub.c4z` from [`c4z/`](c4z/) and add **Driver Hub** under **Agents** in Composer Pro (OS 3.3 or later).
2. For Claude access, install [`extension/control4_driver_hub.mcpb`](extension/) in Claude Desktop (Settings > Extensions > Advanced settings > Install Extension) and enter the hub's Server Address and Password.

Full documentation is in the driver's Documentation tab ([`src/hub/www/documentation.html`](src/hub/www/documentation.html)).

## Graphics

### Icons

![Composer and Navigator icons used by these drivers](docs/icons.png)

Built from the published `.c4z` files with `python3 tools/icon_sheet.py`. Run it again after changing any icon.

## Tested equipment

Confirmed working on real hardware.

| Controller | OS | Driver version | Verified |
| --- | --- | --- | --- |
| Control4 CORE 3 | 4.3.0 | 0.1.0 to 0.2.5 (beta) | MCP server: hub status, driver logs and device variables read from Claude Desktop through the extension. Updater: 0.2.5 installed from GitHub, the driver restarted and reconnected on its own. |

Other controllers running OS 3.3 or later should work but have not been tested yet. Reports are welcome.

## Repository layout

| Path | What |
| --- | --- |
| `c4z/<version>/` | Built drivers for each release |
| `releases.json` | Release list read by the updater (status, stable date, file URLs, SHA-256) |
| `src/hub/` | Driver Hub source (driver.lua, driver.xml, www) |
| `src/addon/hub_reporter.lua` | Add-on any THEORY driver includes to report to the hub |
| `src/addon/theory_updater.lua` | Add-on any THEORY driver includes to update itself; `updater_driver_xml_snippet.xml` has the properties and actions it needs |
| `src/pc-extension/` | Claude Desktop extension source (no dependencies) |
| `src/test_*.lua` | Lua 5.1 test suites (`cd src && lua5.1 test_harness.lua && lua5.1 test_updater.lua`) |
| `tools/releases.py` | Adds releases to `releases.json` and changes their status |

## Release statuses

`alpha`, `beta`, `rc` (release candidate), `stable`, `critical` (stable, skips the auto-update wait), `withdrawn` (hidden). Promote a release with:

```
python3 tools/releases.py status --manifest releases.json --release 0.2.2 --status stable
```

Automatic updates only ever install `stable`/`critical` releases; the wait is counted from `stable_since`.

## Building a driver

```
cd src/hub && cp ../addon/theory_updater.lua . && zip -X -r driver_hub.c4z driver.xml driver.lua theory_updater.lua www && rm theory_updater.lua
```

Versions are dates: `DRIVER_VERSION = 'YYYY.MM.DD.N'` in driver.lua (N = build number that day, from 1) and `<version>YYYYMMDDNN</version>` in driver.xml, e.g. 2026.12.30.1 and 2026123001. Bump both for every build.
