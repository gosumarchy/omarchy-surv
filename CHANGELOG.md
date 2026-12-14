# Changelog

All notable changes to Surv follow [Keep a Changelog](https://keepachangelog.com/)
and versioning follows [Semantic Versioning](https://semver.org/).

## 1.2.0 — 2026-12-14

Motion-alert reliability and security hardening.

### Fixed

- **Wrong-camera notifications.** The chained motion sampler shared one
  process and one camera-name slot; a fetch stalled past the watchdog and
  abandoned late could report its bytes under the *next* camera's name. Each
  launch now carries a per-run generation sentinel and the watchdog kills the
  stalled fetch instead of orphaning it.
- **Phantom alerts on idle streams.** go2rtc answers some requests with small
  error bodies; curl exits successfully on any HTTP status, so those bodies
  were sampled as frames (~100% size delta → instant "motion"). Samples now
  require an HTTP 200 response of plausible JPEG size.
- **Alerts nearly stopped firing.** The watchdog's timestamp was stored in a
  32-bit property; since `Date.now()` passed 2³¹ the staleness test was
  permanently true and the watchdog killed almost every in-flight sample.
  The stamp is now a 64-bit float.

### Changed

- QR session device ids come from `/dev/urandom` (CSPRNG) instead of
  `Math.random`.
- The local event socket fires alerts only for configured cameras with
  per-camera alerts enabled, matching the Frigate path; unknown camera names
  are rejected.
- Xiaomi device ids are validated as digits before reaching `systemctl`
  unit names or the go2rtc source string.
- `frigateUrl` must be an `http(s)` origin; malformed values are ignored.
- Every network fetch now declares `--max-filesize` on top of its time cap.
- In-panel clamps aligned with the manifest schema (poll 5–60 s, cooldown
  5–900 s).

### Removed

- Unused runtime temp directory and dead settings function.

## 1.1.0 — 2026-12-13

### Added

- Alerts & Sounds settings view inside the panel, with live differ
  diagnostics and per-kind preview buttons.
- Frigate events polling (`frigateUrl`) and a local event socket for
  Home Assistant / script triggers.

### Changed

- Motion detection replaced with the JPEG size-delta differ (no Canvas
  pixel sampling); downloads bounded at the transport layer.

## 1.0.0 — 2026-12-11

Initial release: bar widget with go2rtc stream hub, Xiaomi cloud QR sign-in
via micam relay, RTSP and vendor-source cameras, in-panel camera management,
cloud device discovery, per-camera motion alerts, five UI languages.
