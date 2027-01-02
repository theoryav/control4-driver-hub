# Control4 Driver Hub

## Purpose

Driver Hub was created to speed up building and troubleshooting Control4 drivers by closing the loop between debugging, changing the code and deploying it. A desktop computer inside the Control4 network connects Claude to the controller through Driver Hub's built-in MCP server, so debug data from the drivers goes straight to Claude. Claude finds the problem and changes the driver code, and the new build is installed on the controller through the hub. Claude then reads the results from the running driver, and the loop starts again. There is no copying logs out of Composer and no manual driver update for each change.

Deploying works by installing a complete new build (.c4z) that has been published to the driver's GitHub release list (releases.json); its SHA-256 is checked first, and bindings and programming are kept, as with Composer's Update Driver. The hub does not patch code in a running driver. To use the whole loop with your own driver, it needs the hub_reporter.lua add-on (debug data to Claude) and the theory_updater.lua add-on with a GitHub repo that holds its releases (deployment), and the hub's Actions Allowed must be Read-only plus updates (or All actions).

It also keeps THEORY drivers up to date from GitHub. The steps of the loop are in the [setup guide](docs/CLAUDE_SETUP.md#what-it-is-for).

## What it does

A Control4 agent driver by THEORY that:

- **Runs an MCP server on the controller** (off by default, password protected, home network only, auto-off timer) so an AI assistant such as Claude can read driver logs, reports and state, and run actions the drivers allow.
- **Updates THEORY drivers from GitHub**: shows Current Version and Server Version (latest stable), offers any newer version in a dropdown, and can install stable releases automatically after a waiting period (critical releases right away).

**New here? Read [Connecting Claude to the Driver Hub](docs/CLAUDE_SETUP.md)**: what the hub is for (an assistant reading driver logs, reports and state straight from the controller while you troubleshoot or develop a driver, instead of copying from Composer), step-by-step setup, a worked example, adding your own driver, safety settings and connection problems.

## Driver in this repo

| Driver | File | Type | Version | Status | What it does |
|---|---|---|---|---|---|
| Driver Hub | `driver_hub.c4z` | Agent | 2027.01.01.3 | beta | MCP server for Claude plus the GitHub updater for THEORY drivers |

Status is the release status the updater sees in `releases.json` (beta, release candidate or stable). `python3 tools/readme_status.py` checks this table against it, and `--fix` updates it.

## Install

1. Download the latest `driver_hub.c4z` from [`c4z/`](c4z/) and add **Driver Hub** under **Agents** in Composer Pro (OS 3.3 or later).
2. For Claude access, install [`extension/control4_driver_hub.mcpb`](extension/) in Claude Desktop (Settings > Extensions > Advanced settings > Install Extension) and enter the hub's Server Address and Password. Full steps: [docs/CLAUDE_SETUP.md](docs/CLAUDE_SETUP.md).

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
| `docs/CLAUDE_SETUP.md` | Guide: connecting Claude to the hub, examples, adding the add-on to your driver |
| `src/pc-extension/` | Claude Desktop extension source (no dependencies) |
| `src/test_*.lua` | Lua 5.1 test suites (`cd src && lua5.1 test_harness.lua && lua5.1 test_updater.lua`) |
| `tools/releases.py` | Adds releases to `releases.json` and changes their status |

## Release statuses

`alpha`, `beta`, `rc` (release candidate), `stable`, `critical` (stable, skips the auto-update wait), `withdrawn` (hidden). Promote a release with:

```
python3 tools/releases.py status --manifest releases.json --release 0.2.2 --status stable
```

Automatic updates only ever install `stable`/`critical` releases; the wait is counted from `stable_since`.

Each driver's Current Version shows the installed release's status, e.g. `2026.12.30.2 (beta)`. It is read from `releases.json` at every update check, so changing a status here (beta to stable, or withdrawn) shows up in installed drivers without a rebuild.

## Building a driver

```
cd src/hub && cp ../addon/theory_updater.lua . && zip -X -r driver_hub.c4z driver.xml driver.lua theory_updater.lua www && rm theory_updater.lua
```

Versions are dates: `DRIVER_VERSION = 'YYYY.MM.DD.N'` in driver.lua (N = build number that day, from 1) and `<version>YYYYMMDDNN</version>` in driver.xml, e.g. 2026.12.30.1 and 2026123001. Bump both for every build.

Documentation: each driver's Documentation tab (`src/<driver>/www/documentation.html`) is made by `python3 tools/docgen.py` from `src/<driver>/doc.yaml`, driver.xml and driver.lua. Edit doc.yaml, not the HTML. Run `python3 tools/docgen.py --check` before every build: it fails if any property, action, command, event, variable or connection is not documented, or if the version history doesn't match the driver's version.

## Licence

Copyright (c) 2026-2027 Steven Stogrin and THEORY. Released under the MIT licence, see [LICENSE](LICENSE): anyone may use, change, share or sell this code, as long as the copyright and licence notice stay with it. It comes with no warranty.
