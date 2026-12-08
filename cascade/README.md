# Cascade module

This directory contains an independent implementation of the cascade workflow documented by [ServerTechnologies/cascade-for-x-ray](https://github.com/ServerTechnologies/cascade-for-x-ray).

The upstream repository describes:
- VLESS + REALITY over TCP with `xtls-rprx-vision`
- VLESS + REALITY over XHTTP
- Russian domains and IP ranges routed directly
- ad categories routed to a blackhole outbound
- other TCP/UDP traffic routed through the selected upstream VLESS outbound
- RU geoip/geosite database updates

The upstream repository currently has no LICENSE file in its root. This project therefore does not redistribute its `cascad` source file; the shell modules here are a separate implementation of the documented behavior, with additional validation and rollback handling.

## Files

- `cascade-setup.sh`: prompts for an outbound VLESS + REALITY link, downloads the RU geo databases, adds an outbound and routing rules, validates the Xray config, then restarts the service.
- `renew-geo.sh`: downloads and validates replacement geo databases, preserves backups, and restarts Xray.

## Safety behavior

- Supports only `security=reality` and `type=tcp` or `type=xhttp`.
- Reads the VLESS URL without echoing it to the terminal.
- Does not print the remote UUID or REALITY public key.
- Replaces only `geoip.dat` and `geosite.dat`; other files in the Xray data directory are untouched.
- Keeps inbound settings unchanged, including VLESS + TLS clients and the FrameNest fallback.
- Prompts before replacing existing `routing.rules`.
- Saves timestamped copies of the previous config and geo files.
- Runs `xray run -test` before restarting the Xray service.
- Restores the previous config and geo files if validation or restart fails.

## Menu

From the main Xray menu:
- Option 8 configures cascade routing.
- Option 9 refreshes the RU geo databases.

The cascade module changes how client traffic leaves this VPS. Use only a VLESS + REALITY outbound link for a server you control or are authorized to use.
