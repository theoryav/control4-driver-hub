# Connecting Claude to the Driver Hub

This guide is for anyone who wants to try the Driver Hub on their own Control4 system. It explains what the hub is for, how to connect Claude to it, and how to get your own driver reporting to it.

## What it is for

Driver Hub was created to speed up building and troubleshooting Control4 drivers by closing the loop between debugging, changing the code and deploying it. A desktop computer inside the Control4 network connects Claude to the controller through Driver Hub's built-in MCP server, so debug data from the drivers goes straight to Claude. Claude finds the problem and changes the driver code, and the new build is installed on the controller through the hub. Claude then reads the results from the running driver, and the loop starts again. There is no copying logs out of Composer and no manual driver update for each change.

```
  1. Debug    driver logs, reports and state  ->  hub  ->  Claude
  2. Modify   Claude finds the cause and changes the driver code
  3. Build    new .c4z published to the driver's GitHub releases
  4. Deploy   Claude runs update_install  ->  hub installs the build on the controller
  5. Verify   Claude reads the running driver again  ->  back to 1
```

Deploying works by installing a complete new build (.c4z) that has been published to the driver's GitHub release list (releases.json); its SHA-256 is checked first, and bindings and programming are kept, as with Composer's Update Driver. The hub does not patch code in a running driver. To use the whole loop with your own driver, it needs the hub_reporter.lua add-on (debug data to Claude) and the theory_updater.lua add-on with a GitHub repo that holds its releases (deployment), and the hub's Actions Allowed must be Read-only plus updates (or All actions).

It also keeps THEORY drivers up to date from GitHub.

Troubleshooting a Control4 driver usually means a lot of copying and pasting: turn on Debug Mode, copy the Lua output window, paste it into a chat, describe the property values, run a report action, paste that too, and repeat after every change.

The Driver Hub removes that copying. It is an agent driver that runs a small [MCP](https://modelcontextprotocol.io) server on the controller. With it on, an AI assistant such as Claude can read the information directly while you work on a driver:

- **Logs**: log lines your driver sends (and, if you choose, its `print()` output), collected while the server is on.
- **Reports**: the text of report actions, such as a status or diagnostics dump.
- **State**: a snapshot of key values your driver publishes (connection status, modes, temperatures and so on).
- **Project info**: the devices in the project, the version of each installed driver, and the Control4 variables of any device. All read-only.
- **Actions**: actions your driver declares, such as "print a report", "check for updates" or "install update". The hub setting **Actions Allowed** decides which of them Claude may run.

You stay in control. The server is off by default, needs a password, only accepts home-network addresses, and turns itself off on a timer.

Typical uses:

- "The thermostat shows offline. Look at the logs and tell me why." Claude reads the log lines and last report and points at the failing request.
- "I changed the parser. Install the new build and check the state again." Claude runs the update action and compares the state before and after.
- "Which version of each of my drivers is installed?" Claude reads driver versions across the project.

## What you need

- A Control4 controller on OS 3.3 or later, and Composer Pro to add the agent.
- A Windows or Mac computer on the **same home network** as the controller, with [Claude Desktop](https://claude.ai/download) installed.
- The two files from this repository:
  - `c4z/<latest version>/driver_hub.c4z`, the agent.
  - `extension/control4_driver_hub.mcpb`, the Claude Desktop extension. It passes messages between Claude on your computer and the hub on the controller. It has no dependencies and sends nothing anywhere else.

## Step by step

### 1. Add the agent

1. In Composer Pro, go to **Agents**, click **Add**, and add **Driver Hub** from `driver_hub.c4z`. (If it is not listed, add the file to your driver folder first.)
2. On the agent's **Properties** page, set **Password** to a long random value, at least 8 characters.
3. Leave **Actions Allowed** on **Read-only actions** for now.
4. Set **MCP Server** to **On**.
5. **Server Status** should say On, and **Server Address** shows something like `http://192.168.1.50:8765/mcp`. Copy that address.

### 2. Install the extension in Claude Desktop

1. Open Claude Desktop, then **Settings > Extensions > Advanced settings > Install Extension**, and choose `control4_driver_hub.mcpb`. (Double-clicking the file may do nothing. Use the Install Extension button.)
2. In the extension's settings, paste the **Server Address** into **Hub address** and enter the same **Password**.
3. Make sure the extension is enabled.

### 3. Check that it works

Start a new chat and ask:

> Use the Control4 Driver Hub to show the hub status.

Claude should call `hub_status` and list the server timers and every driver that reports to the hub. A new system shows only the hub itself until your drivers include the add-on (see below). You can also check:

> List the devices in my Control4 project.

If Claude says the hub did not answer, see [Connection problems](#connection-problems).

You can also check the hub from any browser on the home network: `http://<controller address>:8765/health` answers `ok` without a password.

## What Claude can do

| Tool | What it does |
| --- | --- |
| `hub_status` | Server timers, controller time, and every reporting driver with its version and actions |
| `list_drivers` | The drivers reporting to the hub, with device id, version, last contact and their actions |
| `get_logs` | Recent log lines from drivers (newest last). Only collected while the server is on |
| `get_reports` | The latest reports a driver produced, including results of actions run through the hub |
| `get_state` | The latest state snapshot a driver published |
| `run_action` | Run an action a driver declared, if **Actions Allowed** permits it |
| `list_project_devices` | Devices in the project (id, name, type, driver file). Read-only |
| `get_driver_versions` | Version and dates from each installed driver's driver.xml. Read-only |
| `get_device_variables` | Control4 variables of any device or proxy. Read-only, secret-looking values masked |

Project-wide tools work for every driver, including ones that do not use the add-on. Logs, reports, state and actions only come from drivers that include `hub_reporter.lua`.

## A worked example

Say you are writing a cloud thermostat driver and it keeps showing Offline.

1. Turn **MCP Server** on, and in the chat say:
   > My Example Thermostat shows Offline. Check its logs, state and last report and tell me what's wrong.
2. Claude calls `list_drivers` to find the driver, then `get_logs` and `get_state` for it. If your driver declares a read-only `status_report` action, Claude can run it to get a fresh report without you touching Composer.
3. Claude answers with what it found, for example: "the sign-in succeeds, but every status request returns HTTP 401 about 60 minutes later, so the token refresh isn't being called." It quotes the log lines that show it.
4. You fix the code and build a new `.c4z`. If your driver uses the updater add-on (`theory_updater.lua`) and you publish the build, Claude can install it with `run_action` (`update_install`). That needs **Actions Allowed** set to **Read-only plus updates**. Otherwise update the driver in Composer as usual.
5. Ask Claude to check again. It reads the new logs and state and confirms the fix, or finds the next problem.

The same loop works during development: ask Claude to compare a raw reply in a report with what your parser produced, or to watch the logs while you press a button in the app.

## Getting your own driver reporting

Add `src/addon/hub_reporter.lua` to your driver. It is self-contained and safe when no hub is installed: every call does nothing until a hub is found.

1. Copy `hub_reporter.lua` next to `driver.lua` and include it at the root of your `.c4z`.
2. At the top of `driver.lua`:
   ```lua
   require('hub_reporter')
   ```
3. In `OnDriverLateInit`:
   ```lua
   HubReporter.Setup({
     name    = 'Example Thermostat',
     version = DRIVER_VERSION,
     actions = {
       { id = 'status_report', label = 'Status Report', readonly = true,
         description = 'Connection, last reply and errors (no secrets)',
         run = function(args) return BuildStatusReport() end },
     },
     state = function() return { online = S.online, mode = S.mode, temp = S.temp } end,
     capturePrint = false,   -- true also forwards print() lines while the hub listens
   })
   ```
4. Anywhere in your code:
   ```lua
   HubReporter.Log('info', 'Signed in')          -- levels: debug, info, warn, error
   HubReporter.Report('Status Report', text)     -- e.g. at the end of a Composer report action
   HubReporter.PushState()                       -- after a state change, if you gave state()
   ```

Notes:

- `Setup` hooks `ExecuteCommand` for the hub's own commands and passes everything else on to your code.
- An action's `run(args, ctx)` returns text, or `text, false` on failure. For slow work, return `nil` and call `HubReporter.ActionResult(ctx, text, ok)` when done.
- Mark an action `readonly = true` only if it changes nothing. Give an update action `kind = 'update'`. Every other action counts as one that changes something, and runs only under **All actions**.
- The hub masks values that look like passwords, tokens, keys or cookies, but don't log secrets in the first place.
- After adding the add-on, press **Ask Drivers to Check In** on the hub, or restart the driver.

## Safety settings

- **MCP Server** is off by default. It turns itself off after **Auto Off After** (15 minutes to 8 hours, default 1 hour), and is always off after a controller reboot. If the hub updates itself while the server is on, it comes back on for the rest of its timer.
- **Password** is required on every request. Five wrong passwords in 5 minutes block that address for 15 minutes.
- Only home-network addresses can connect (10.x, 172.16 to 31.x, 192.168.x, 127.x). **Allowed Client IPs** narrows this further, for example to your PC's address. **Never forward the port on your router.**
- Requests from web pages on public sites are refused.
- **Actions Allowed**:
  - **None**: Claude can only read.
  - **Read-only actions** (default): reports and status actions only.
  - **Read-only plus updates**: also lets Claude install driver updates.
  - **All actions**: also actions that change something, such as commands to a device. Use this only while you are actively testing, and tell Claude what it may and may not do.
- Output is masked for secrets, including the hub's own password.

## Connection problems

| What you see | What to do |
| --- | --- |
| Claude says the hub did not answer (`ECONNREFUSED`) | The server is off, usually because its timer ran out. Set **MCP Server** to On again. |
| Claude says the hub did not answer (`UND_ERR_SOCKET`) right after an update | The hub is restarting. Wait about a minute and ask again. |
| `timed out` | The PC is not on the same network as the controller, or the address is wrong. Check **Server Address** against the extension settings. |
| `wrong password (HTTP 401)` | The extension password doesn't match the hub's **Password**. |
| `blocked for 15 minutes (HTTP 429)` | Too many wrong passwords from this PC. Fix the password and wait 15 minutes. |
| **Server Status** says set a Password | The password is missing or shorter than 8 characters. |
| **Server Status** says could not open port | Another driver uses the port. Pick another **Port** and update the address in the extension. |
| A driver is missing from `list_drivers` | It doesn't include `hub_reporter.lua` yet, or hasn't checked in. Press **Ask Drivers to Check In**. |
| No log lines | Logs are only collected while the server is on. Reproduce the problem after turning it on. |
| New hub tools don't appear after an update | Claude Desktop caches the tool list. Turn the extension off and on again. |

## What has been tested

| Setup | Status |
| --- | --- |
| Claude Desktop extension on Windows, controller CORE 3 on OS 4.3 | Tested: all tools, and driver update installs through `run_action` |
| Claude sessions in the Claude apps that are linked to that Claude Desktop app | Tested: the hub's tools are available there while Claude Desktop is running |
| Claude Desktop extension on macOS | Untested. The extension declares macOS support and has no Windows-only code |
| Other MCP clients connecting straight to the hub over HTTP (for example Claude Code with `claude mcp add --transport http <name> http://<controller>:8765/mcp --header "Authorization: Bearer <password>"`) | Untested. The hub speaks JSON-RPC over HTTP with plain JSON replies (no SSE) |
| Controller OS earlier than 4.2 | Untested. `get_driver_versions` needs OS 4.2 or later |

## Technical reference

- `POST /mcp`, JSON-RPC 2.0 over HTTP/1.1, plain JSON responses (no SSE), header `Authorization: Bearer <password>`.
- Protocol versions 2024-11-05 to 2025-11-25 (initialize handshake) and 2026-07-28 (stateless).
- `GET /health` answers `ok` without a password.
- Drivers talk to the hub with `C4:SendToDevice`, so no network traffic leaves the controller for driver reporting.
- The extension source is in [`src/pc-extension/`](../src/pc-extension/). It forwards each request to the hub and returns the answer. It has no dependencies.
