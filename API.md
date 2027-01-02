# Driver Hub API reference

Endpoint notes for the Driver Hub family (Driver Hub agent, the hub_reporter add-on, the theory_updater add-on, the PC extension). Last updated 2027-01-01.
Every endpoint and message the hub and its add-ons use. No real passwords, addresses or device ids.

**Used**: called today. **Confirmed**: seen working on a real controller (date).

## Transport and auth

- The hub runs a small **MCP server** (Model Context Protocol, JSON-RPC 2.0 over HTTP) on the controller, so Claude can read driver logs and reports and run allowed actions.
- Off by default; turns itself off after **Auto Off After**. Port from the **Port** property (default 8765); the address is shown in **Server Address**.
- Every request needs `Authorization: Bearer <hub password>` (the **Password** property). No password set = the server does not start.
- Only private LAN addresses (10/8, 172.16/12, 192.168/16, 127/8) may connect. 5 bad passwords in 5 minutes block that address for 15 minutes. Requests with a browser `Origin` from a public site are refused.
- Everything returned is redacted: passwords, tokens, keys, cookies, bearer values, JWTs and the hub password are masked; drivers also mask their own ids.
- Requests must send `Content-Length` (no chunked bodies), up to 64 KB.

## HTTP endpoints (on the controller)

### GET / and GET /health
- No password needed. Returns `ok` (text); the `Server` header carries the hub name and version.
- Used: yes (the PC extension checks the hub). Confirmed 2026-12-30.

### POST /mcp
- JSON-RPC 2.0. Protocol versions answered: 2026-07-28, 2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05. Batches (2025-03-26) are answered one by one; a deferred action result inside a batch is not supported.
- Methods: `initialize`, `notifications/initialized`, `ping`, `tools/list`, `tools/call`.
- `OPTIONS /mcp` answers 204 (Allow: POST); other methods 405; other paths 404.
- Used: yes. Confirmed 2026-12-30.

### MCP tools (tools/call)

| Tool | Arguments | Returns | Kind |
|---|---|---|---|
| `hub_status` | | Server timers, controller time, every reporting driver with version, last contact and actions | read |
| `list_drivers` | | Reporting drivers: device id, version, last contact, declared actions (with read-only flag) | read |
| `get_logs` | `driver`, `contains`, `level` (debug/info/warn/error), `since` (seq), `limit` (default 100, max 500) | Log lines collected while the server is on, plus hub events, each with `seq` | read |
| `get_reports` | `driver`, `limit` (default 1, max 5) | Latest reports per driver, including action results | read |
| `get_state` | `driver` (required) | The driver's latest state snapshot | read |
| `run_action` | `driver`, `action`, `args`, `wait_seconds` (default 20, max 60) | The action's result text; a late result goes to `get_reports` | allowed per **Actions Allowed**: None, Read-only actions (default), Read-only plus updates, All actions |
| `list_project_devices` | `contains` | Devices in the project: id, name, type, driver file | read |
| `get_driver_versions` | `contains`, `device_id` | Version and dates from each installed driver.xml | read |
| `get_device_variables` | `device_id` (required) | Control4 variables of a device or proxy, secret-looking values masked | read |

Used: all. Confirmed 2026-12-30 and 2026-12-31.

## PC extension (Claude Desktop)

- A `.mcpb` desktop extension (Node). Settings: `hub_url` (the Server Address) and `hub_password`, passed as `HUB_URL` / `HUB_PASSWORD`.
- It forwards Claude's MCP requests to `POST /mcp` on the hub with the bearer password, and lists the same tools. Nothing else leaves the home network.
- Used: yes. Confirmed 2026-12-30.

## Messages between the hub and drivers (hub_reporter add-on)

Control4 `SendToDevice`; all parameters are strings. `DATA` is JSON. Long data is split with `PART` / `PARTS` and a request id (`RID` or `REQ`), and put back together by the hub.

Driver to hub:

| Message | Parameters | Meaning |
|---|---|---|
| `HUB_REGISTER` | `DEVICE`, `DATA` {name, version, file, actions[] with id, label, readonly} | Driver announces itself and its actions |
| `HUB_LOG` | `DEVICE`, `DATA` (list of log lines with level) | Log lines, sent only while the hub is capturing |
| `HUB_REPORT` | `DEVICE`, `TITLE`, `DATA` | A report (e.g. zone report) |
| `HUB_STATE` | `DEVICE`, `DATA` (state object) | State snapshot (throttled by each driver) |
| `HUB_ACTION_RESULT` | `DEVICE`, `REQ`, `ACTION`, `OK` (1/0), `DATA` | Result of a `HUB_RUN_ACTION` |

Hub to driver:

| Message | Parameters | Meaning |
|---|---|---|
| `HUB_HELLO` | `HUB` (device id), `CAPTURE` (true/false), `VERSION` | Hub started or found the driver; driver registers |
| `HUB_CAPTURE` | `HUB`, `ON` | Start or stop sending log lines (on while the MCP server is on) |
| `HUB_GET_STATE` | | Ask for a state snapshot now |
| `HUB_RUN_ACTION` | `REQ`, `ACTION`, `ARGS` (JSON) | Run a declared action |

The add-on finds the hub by file name `driver_hub.c4z` (proxy `driver_hub`) and does nothing when no hub is installed. Used: all. Confirmed 2026-12-30 with every family.

## GitHub updater (theory_updater add-on, in every driver)

### GET https://raw.githubusercontent.com/{owner}/{repo}/main/releases.json
- Headers: `User-Agent: THEORY-Control4-Updater/<add-on version>`, `Cache-Control: no-cache`.
- Returns: `family`, `releases[]` with `version`, `status` (alpha, beta, rc, stable, critical, withdrawn), `critical`, `published`, `stable_since`, `notes`, and `files` {file name: `version`, `url`, `sha256`}.
- Used: yes (Check for Updates, the Available Versions list, automatic checks). Confirmed 2026-12-30.

### GET <file url> (raw.githubusercontent.com, the c4z in the repo)
- Returns: the `.c4z`. The sha256 must match releases.json, or nothing is installed.
- The file is then written to the controller's driver store and Director is asked to run the same driver update Composer runs (UpdateProjectC4i), so every device using that file updates and keeps bindings and programming. This is not documented by Control4 and may stop working after an OS update; it then fails safely.
- Used: yes (Install Selected Version, Install Latest Stable, hub `update_install`). Confirmed 2026-12-30 (Whirlpool and Echo updates through the hub).
