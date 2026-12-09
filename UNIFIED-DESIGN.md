# Xray Unified — architecture

This branch is the integration work area. The existing `main` branch and the currently installed VPS are not changed by this branch.

## Included capabilities

- VLESS TCP with XTLS Vision when using REALITY.
- VLESS XHTTP with TLS or REALITY.
- Hysteria2 over QUIC/UDP with optional Salamander obfuscation.
- Two explicit REALITY target modes:
  - **Local fallback** — the server's own FrameNest site behind loopback Nginx.
  - **External target** — an administrator-selected HTTPS host, checked for DNS, TLS 1.3 and HTTP/2 before use.
- Own-domain TLS certificates for TLS inbounds, Hysteria2, local fallback and HTTPS subscriptions.
- Single user store with one UUID per user, per-user REALITY shortId, client-specific spiderX and share links/QR.
- HTTPS subscriptions with per-user random tokens and access logging disabled.
- Existing cascade and RU geo-update modules from this repository.
- MIGRATE/CLEAN workflow with a backup before writing configuration.
- Hysteria2 updates downloaded to a temporary file, checksum-verified, then atomically renamed over the installed binary.

## Design rules

- The REALITY server configuration contains target, serverNames, privateKey and shortIds.
- Fingerprint and spiderX are client-side values. They are emitted in client links, not written as server-side REALITY fields.
- TCP+REALITY may use Vision. XHTTP does not use Vision flow control.
- Local REALITY fallback listens only on loopback. External target mode is opt-in and displays the Xray warning that unauthenticated connections are forwarded to target.
- No automatic UFW activation. When UFW is already active, the installer adds only the selected service ports; the provider firewall remains a separate step.
- No claim of DPI invisibility. Actual network behaviour depends on the selected target, client implementation and the network being tested.

## Licensing

The two repositories owned by this project and the REALITY/Vision reference project publish MIT licenses. The `work140200-beep/xray-subscription` repository currently has no license file in its repository tree. Its implementation is therefore not copied into this repository; its feature requirements are being reimplemented independently.

## Validation required before merging

1. Bash syntax and ShellCheck.
2. Xray `run -test` for TLS/TCP, TLS/XHTTP, REALITY/TCP+Vision and REALITY/XHTTP.
3. Hysteria2 config validation and checksum verification.
4. MIGRATE from an existing `users.json`, legacy inbound config and `.keys`.
5. CLEAN creates a new main user without destroying the backup.
6. Port-collision tests, local fallback test, external target validation and certificate-renew hook test.
7. Subscription response contains only the requested user's links and token paths are not written to access logs.
8. Verify rollback and confirm no SSH/UFW/fail2ban configuration is altered.
