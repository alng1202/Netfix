# The `netfix` command line: commands and report convention (schema `netfix/2`)

`netfix` is the command-line side of Netfix, for AI agents and people. An agent connects to a computer (usually
over SSH), runs `netfix <command>`, and reads the report Netfix prints (or saves, when asked). Every operating system's `netfix` follows this
document exactly, so the same agent code works on macOS and Windows.

Netfix contains no AI. The agent is an outside caller; `netfix` only gathers facts and finds problems on the
computer it runs on and its local network. **It is look-only:** it never changes anything. Reports list the fixes
for each problem; a person runs them in the app.

**Local only.** Every command stays on this computer and its local network (the network
connection, the router, other devices on the network) and never contacts internet servers. The network is checked on
OSI layers 1–4 only; there are no internet checks (no website test, no speed test, no layers 5–7).

| | macOS | Windows |
|---|---|---|
| Program | `/usr/local/bin/netfix`: a small script that runs the Netfix app's own binary in command-line mode (`NETFIX_CLI=1`) | `C:\Program Files\Netfix\netfix.exe` (`netfix-windows`, built with `Windows/scripts/build.ps1`), on the system PATH |
| Installed by | The Netfix installer (`build-pkg.sh`) or `macOS/scripts/install-cli.sh` | `Windows/scripts/install.ps1` as administrator (copy the folder or `Netfix-Windows.zip` to other PCs) |
| Code | `macOS/Sources/Netfix/CLI/MacCLI.swift` (reuses the app's checks) | `Windows/Sources/NetfixWindows/` (Windows PowerShell 5.1, `netsh`, `arp`, `ping`; nothing needs an administrator) |
| Shared | `CLI/Sources/NetfixCLIKit/`: report format, files, commands, `--help`, exit codes, LAN/host/connection tests | same (Winsock in `WinSock.swift`) |

There is no Linux `netfix` any more (it was removed with schema `netfix/2`).

## 1. Calling it

```bash
netfix --help                                  # the list of commands
ssh user@192.168.1.27 /usr/local/bin/netfix check  # over SSH: use the full path (SSH's PATH leaves out /usr/local/bin)
```

**By default the report prints to stdout (text, or JSON with `--print json`) and nothing is saved.**

With `--save` (or `--report_out <folder>`), the report is saved as two files and stdout is:

```
netfix: 1 thing to look at (1 problem, 0 warnings)
txt:  /Users/pat/Netfix/txt/netfix_C02EXAMPLE01_2026-12-08_170211Z.txt
json: /Users/pat/Netfix/json/netfix_C02EXAMPLE01_2026-12-08_170211Z.json
```

Line 1 is `netfix: <summary>`; then `txt:  <path>` and `json: <path>`. `--save --print txt|json` prints the report
itself instead and writes `netfix: saved <txt path> and <json path>` to stderr. Progress messages go to stderr, and
only when stderr is a terminal.

### Commands

| Command | Report sections it fills |
|---|---|
| `device-info` | `device`, `interfaces` |
| `network-info` | `network`, `interfaces`, `wifi`, `vpns` |
| `health` | `health`, `top_cpu`, `top_memory` (+ issues about the computer itself) |
| `check [--scope all\|network\|performance\|hardware\|sound]` | `check`, `layers`, `layer_findings` for network layers 1–4 (+ `printers`, `audio`… depending on scope). `--scope local` is the same as `network` |
| `connection-test [--seconds 60]` | `connection_test`: pings the router once a second (nothing past the router) |
| `scan-lan` | `lan`, `lan_devices` |
| `host-info <ip>` | `host`, `host_ports`: one device on this computer's network. An internet address isn't contacted: `valid: no`, `local_network: no`, and a line in `errors` (exit 3) |
| `printers` / `displays` / `bluetooth` / `audio` | `printers` / `displays` / `bluetooth`, `bluetooth_devices` / `audio`, `audio_outputs`, `audio_inputs` |
| `capabilities` | prints JSON describing every command, option and section (no file) |
| `help`, `version` | print only |

Commands may also be typed as options or with underscores: `--device-info`, `device_info`.

### Options

| Option | Meaning |
|---|---|
| `--print txt\|json` | Print the report as text (default) or JSON |
| `--save` | Also save the report as `.txt` and `.json` files (section 2) and print their paths. Off by default |
| `--report_out <folder>` | Save in `<folder>/txt` and `<folder>/json` instead of `~/Netfix` (also `NETFIX_REPORTS_DIR`); implies `--save` |
| `--redact` | Replace serial numbers, hardware IDs, MAC addresses, computer/user/network names with `redacted` (IP addresses stay) |
| `--quiet` | No progress messages |
| `--scope …` | `check` only: which part to check |
| `--seconds N` | `connection-test` only: 5 to 600 (default 60) |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Nothing wrong found |
| 1 | Problems found (`issues` isn't empty) |
| 2 | Bad command or option (nothing ran) |
| 3 | Nothing wrong found, but some checks were skipped or failed to read (`skipped` or `errors` isn't empty) |
| 4 | Netfix itself failed (e.g. couldn't save the report; the report goes to stdout instead) |

## 2. Report files (only with `--save` or `--report_out`)

- Folder: `~/Netfix/txt/` (for people and `cat`) and `~/Netfix/json/` (for programs). The home folder of whoever ran it.
- One report per saved run, as both files, with the same base name: `netfix_<serial>_<YYYY-MM-DD>_<HHMMSS>Z`.
  - `<serial>`: the maker's serial number (letters, digits and dashes only); on Windows, when the maker left it blank, the machine ID.
  - Date and time are UTC. A new run never overwrites an old one.
- Reports older than **90 days** are deleted at the start of each saved run (by the date in the name; only files named like
  reports are touched).
- Uninstalling Netfix on macOS moves `txt/` and `json/` to `~/Documents/Netfix Reports/` rather than deleting them.

## 3. The format

### Text (`.txt`)

```
# Netfix report
# os: macos
# os_version: macOS 26.1 (25B78)
# hostname: pats-mbp
# serial: C02EXAMPLE01
# serial_source: hardware
# netfix_version: 1.0
# status: issues
# summary: 1 thing to look at (1 problem, 0 warnings)

[check]
scope: all
layers_checked:
  - 1
  - 2
lowest_failing_layer: n/a

[layers.1]
layer: 1
name: Physical
status: warning
summary: Wi-Fi signal: Fair · RSSI -68 dBm

[issues.1]
code: sound.speakers_off
severity: problem
layer: n/a
...
```

### JSON (`.json`)

Same fields, same order, plus the full header (`schema`, `command`, `args`, `created`, `duration_ms`):

```json
{
  "schema": "netfix/2", "command": "check", "args": ["check"], "created": "2026-12-08T17:02:11Z", "os": "macos",
  "os_version": "...", "hostname": "...", "serial": "...", "serial_source": "hardware", "netfix_version": "1.0",
  "duration_ms": 21402, "status": "issues", "summary": "...",
  "sections": {
    "check": {"scope": "all", "layers_checked": ["1", "2"], "lowest_failing_layer": "n/a"},
    "layers": [{"layer": 1, "name": "Physical", "status": "warning", "summary": "..."}]
  },
  "issues": [{"code": "sound.speakers_off", "severity": "problem", "layer": "n/a", ...}],
  "healthy": [{"topic": "connection", "detail": "Connected"}],
  "skipped": [{"check": "wifi signal", "reason": "..."}],
  "errors": []
}
```

### Rules (every OS, every command, now and later)

1. **Header.** Every report starts with the same 13 header fields, in this order: `schema, command, args, created, os,
   os_version, hostname, serial, serial_source, netfix_version, duration_ms, status, summary`. In `.json` they're
   top-level keys. The `.txt` report, for people, starts with the computer: it shows them as `# key: value` lines
   but leaves out `schema`, `command`, `args`, `created` and `duration_ms` (the time is also in the saved file's name).
   Programs should read the `.json`.
2. **Sections.** `[name]` is one object (`sections.name`). `[name.N]` is item N (from 1) of a list (`sections.name[N-1]`).
   An empty list is still written, as `[name]` with `count: 0` (`{"count": 0}`), so "none" is never mistaken for "not checked".
3. **Keys** are lowercase snake_case, never renamed once released. **Units go in the key name**: `_ms`, `_mbps`,
   `_gb` (GiB for memory, GB for storage), `_mb`, `_percent`, `_dbm`, `_c`, `_hz`, `_ghz`, `_seconds`.
4. **No missing keys.** A command writes the same keys on every OS and every run. A value that couldn't be read is
   `unknown` (JSON `null`); a value that doesn't exist on this computer or OS is `n/a` (JSON `"n/a"`).
5. **Values.** Yes/no → `yes`/`no` (JSON `true`/`false`). Numbers have at most 2 decimals. Times are ISO 8601 UTC
   (`2026-12-08T17:02:11Z`). Lists are `  - item` lines (JSON arrays of strings); an empty list is `none` (`[]`).
   Text is one line, plain ASCII punctuation.
6. **Enumerated values** are lowercase snake_case words: `status: connected | not_connected | off`,
   `type: wifi | ethernet | vpn | other`, `state: ready | printing | paused | not_answering | not_on_this_network | not_checked`.
7. **Every report ends with four lists**, always present: `issues`, `healthy`, `skipped`, `errors`.
8. **OS-only facts** that have no equivalent elsewhere get `n/a` on the other OSes rather than a different key.
   A whole section that only exists on one OS is named `platform_<os>` (none yet).
9. **Changes.** Adding a key or section is allowed within a schema version (agents must ignore keys they don't know).
   Renaming or removing one, or changing a value's meaning, needs the next version (`netfix/3`).
   `netfix/2` (from `netfix/1`) removed `site-check`, `speed-test`, network layers 5–7, the `site` and `speed` sections,
   `check.online`, `layers.needs_internet`, the `connection_test` internet keys (`internet_host`, `online`,
   `internet_*`) and the `internet.*`, `security.*` and other layer 5–7 issue codes; `host-info` no longer probes
   internet addresses; `--scope local` became an alias of `network`; the Linux `netfix` was dropped.

### Issues

| Key | Meaning |
|---|---|
| `code` | Stable ID, `<topic>.<problem>` in snake_case: `connection.weak_signal`, `router.no_ip`, `websites.local_dns_down`, `sound.speakers_off`, `storage.storage`. Some carry a name: `processor.cpu_<app>`, `printers.printer_paused_<queue>`. Same code for the same problem on every OS. |
| `severity` | `problem` (something is broken) or `warning` (worth a look) |
| `layer` | OSI layer 1–4 for network problems; `n/a` for the computer itself |
| `topic` | `connection, router, vpn, websites, processor, memory, network_usage, storage, temperature, battery, displays, dock, printers, upkeep, sound, microphone, call_audio, camera, screen_sharing, bluetooth, host` |
| `title`, `explanation` | Plain language, as the app shows them |
| `steps` | What a person should do, one short action each; the last one says who to ask |
| `fix_ids`, `fixes` | The one-click fixes the app offers (`restart_wifi` / "Restart Wi-Fi"). Look-only: `netfix` never runs them. |
| `technical` | Details for engineers, or `n/a` |

Issues are bottom-up: when a layer fails, problems above it are only its consequences and aren't listed
(`check.lowest_failing_layer` says where to start).

### The local-only rule

Every check (layers 1–4, `connection-test`, `scan-lan`, `host-info`, printers…) only touches this computer and the
local network, so it works the same with or without the internet. Nothing contacts an internet server; DNS servers
are only asked when they're on the local network (usually the router).

## 4. Section keys

The keys below are the contract. A new OS must write all of them (`unknown` / `n/a` where it can't).

| Section | Keys |
|---|---|
| `device` | computer_name, hostname, model, model_id, processor, cpu_cores, memory_gb, storage_total_gb, storage_free_gb, os, os_version, kernel_version, architecture, serial, serial_source, hardware_uuid, last_restart, uptime_seconds, user |
| `interfaces.N` | name, type, description, status, is_primary, ip_addresses, prefix_length, ipv6_addresses, mac_address (hardware), private_mac_address (the address the network sees, when different), link_mbps |
| `network` | primary_interface, primary_type, ip_address, prefix_length, router, router_mac_address, dhcp, dns_servers, online (a default route exists; nothing is contacted to find out), vpn_on, proxy_on, proxies |
| `wifi` | interface, present, power_on, connected, ssid, signal_dbm, noise_dbm, signal_quality (strong/fair/weak), channel, band_ghz, link_mbps |
| `vpns.N` | name, status (on/off/connecting/turning_off/not_set_up), provider, stays_on |
| `health` | cpu_cores, cpu_used_percent, load_1m, load_5m, load_15m, memory_total_gb, memory_available_gb, memory_free_percent, swap_used_gb, storage_total_gb, storage_free_gb, storage_used_percent, temperature (normal/warm/hot/too_hot), temperature_c, battery_percent, battery_charging, power_source (ac/battery), uptime_seconds, last_restart |
| `top_cpu.N`, `top_memory.N` | name, pid, cpu_percent (of one core), memory_mb |
| `check` | scope, layers_checked, lowest_failing_layer, lowest_warning_layer |
| `layers.N` | layer (1–4), name, status (pass/warning/fail/skipped), summary |
| `layer_findings.N` | layer, title, status (pass/info/warning/fail/skipped), detail |
| `connection_test` | seconds, router, router_sent, router_lost, router_loss_percent, router_median_ms, router_jitter_ms, router_longest_outage_seconds |
| `lan` | interface, this_computer_ip, subnet, router, addresses_scanned, devices_found |
| `lan_devices.N` | ip_address, mac_address, hostname, answers_ping, is_router |
| `host` | ip_address, valid, local_network, same_subnet, is_router, reachable, answers_ping, ping_ms, ping_loss_percent, hostname, mac_address, open_ports, services |
| `host_ports.N` | port, service, state (open/closed/no_answer/error) |
| `printers.N` | name, queue, state, address_in_settings (the IP address or name this computer prints to), address_type (fixed_ip/name/bonjour/usb/other), ip_address (where the printer is now, looked up on every run), network_name (the printer's own announced name, e.g. `PRN00001.local`, which stays the same when its IP address changes). A fixed-IP printer that's now announcing from another address is reported as `printers.printer_moved_<queue>` |
| `displays.N` | name, connection (built_in/direct/dock), width, height, refresh_hz, state (on/asleep/mirroring/off), mirror_of |
| `bluetooth` | present, on, devices_connected |
| `bluetooth_devices.N` | name, kind, connected, battery_percent, address |
| `audio` | output_device, output_muted, output_volume_percent, input_device, input_muted, input_volume_percent |
| `audio_outputs.N`, `audio_inputs.N` | name, connection (built in/usb/bluetooth/…), in_use, muted, volume_percent |

## 5. For agents

1. Run `netfix capabilities` once to learn the commands (or read this file).
2. Run a command and read stdout: the report itself (`--print json` to parse it). The exit code alone gives the
   verdict: 0 or 3 means nothing wrong found.
3. Start with `issues` (most serious first), then `skipped`.
4. Tell the person the issue's `title` and `steps`. Name the `fixes` they can click in the Netfix app.
5. To keep a report on the computer (to `cat` later, or to compare before and after), add `--save`: stdout is then the
   summary and the two paths, and older saved reports stay with an earlier time in their names.

## 6. Adding an OS

Windows was built to this checklist (`Windows/Sources/NetfixWindows`, `Windows/Tests/NetfixWindowsTests`, and the **Windows** GitHub
workflow, which builds and runs it on Windows). What Windows can't give without an administrator or the Windows app
APIs is `unknown`: temperature (administrator, and only some PCs), Bluetooth batteries and device kinds, each monitor's
resolution when there's more than one, the volume of speakers and microphones that aren't the default, and Wi-Fi
details on Windows 11 builds that need Location turned on (listed under `skipped`). `netsh`'s labels are English;
on other languages the Wi-Fi values are `unknown`. Over SSH, Windows' OpenSSH Server runs as the signed-in user's
account but not in their desktop session, so the sound defaults are that account's.

Build a `netfix` for a new OS that:

1. Uses `NetfixCLIKit` if it's Swift (Swift runs on Windows), or reimplements sections 1–3 of this document exactly
   (commands, options, exit codes, file names and folders, `.txt` and `.json` format).
2. Writes every key in section 4 for each command, `unknown` / `n/a` where it can't.
3. Uses the same issue codes for the same problems (match the macOS app's `IssueCode`s and `MacHealth` IDs).
4. Follows the local-only rule and the look-only rule.
5. Windows specifics: folder `C:\Users\<name>\Netfix\txt|json`; `os: windows`; serial from `Win32_BIOS.SerialNumber`
   (`serial_source: machine_id` with the Windows MachineGuid when the maker left it blank); read files with `type` or
   `Get-Content`; over SSH via Windows' built-in OpenSSH Server (`ssh user@pc "C:\Program Files\Netfix\netfix.exe" check`).
6. Ships tests with sample command output, like `Windows/Tests/NetfixWindowsTests/WindowsParserTests.swift`.
