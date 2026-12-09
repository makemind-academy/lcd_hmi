# lcd-hmi

A C panel exposes its abilities as tools; the screen is a definition the bridge serves; the runtime draws it and the setpoint moves the heater.

Article: [lcd-maker-hmi-in-30min](https://makemind.dev/en/build/lcd-maker-hmi-in-30min)

## What is here

- `panel_firmware/` — C stand-in for the panel's microcontroller, built by `verify.sh`. Its peripherals (a temperature loop, a PWM backlight) are named tools, and the temperature really climbs toward the setpoint on a first-order model. Line-JSON over stdio is the UART message layer.
- `bridge_server/` — Dart MCP server (`mcp_server` from pub.dev). It re-exposes the firmware's tools and serves the screen as a `ui://` resource. No device logic — it is the wire between the C and the definition.
- `captures/` — screenshots and video frames taken from AppPlayer by `verify.py`.
- `verify.py`, `verify.sh` — the check.

```
panel_firmware (C)  ──stdio/UART──▶  bridge_server (Dart · mcp_server)  ──MCP──▶  AppPlayer
   the peripherals                     tool proxy + screen definition             draws it, buttons call tools
```

Nothing is reflashed to change the screen. The definition is a resource, and the panel keeps its firmware.

## Open it in AppPlayer

Add a server app with command `dart`, arguments `run <absolute path>/bridge_server/bin/server.dart`. The server finds its own files from where it is, so no working folder is needed. The bridge starts the firmware itself.

## Verify

```bash
bash verify.sh
```

Needs AppPlayer with the debug MCP on (see `tools/README.md`). The script compiles the firmware, drives the player, raises the setpoint, and writes `captures/`.
