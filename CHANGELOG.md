# Changelog

All notable changes to Surv follow [Keep a Changelog](https://keepachangelog.com/)
and versioning follows [Semantic Versioning](https://semver.org/).

## 1.3.2 — 2026-12-17

Faster recovery when a Xiaomi camera drops its stream.

### Changed

- The motion differ now revives a watched camera's dead relay after three
  consecutive dead samples (~30 s) instead of five (~50 s).
- Documented the recommended `micam@.service` unit: `Restart=always`,
  because micam exits with status 0 when the camera stops sending and an
  `on-failure` policy would leave the stream dead.

## 1.3.1 — 2026-12-17

Wake-from-sleep reliability for Xiaomi relays.

### Fixed

- **"Relay did not come up in time" after cameras sleep.** Xiaomi cameras
  stop sending when idle; the micam relay exits by design. The next wake-up
  needs a full P2P handshake plus the camera booting, which outlasted the
  old 60 s wait. Surv now waits 90 s, restarts the relay once on its own,
  and only then reports — with a message that says what happened.
- **Stale relay state within a session.** The relay service map was probed
  once per shell session; relays that died later (sleeping camera) looked
  "active" forever and blocked restarts. The map now refreshes with every
  status check.

### Added

- The motion differ revives a watched camera's relay automatically after
  five consecutive dead samples, so alerting resumes by itself.

## 1.3.0 — 2026-12-16

Faster events, friendlier settings.

### Changed

- **Parallel sampling.** The differ fetches all watched cameras in a single
  batched `curl -Z` call per tick instead of one chain of serial fetches.
  Detection lag is now bounded by the poll interval plus one round-trip
  (a person crossing is no longer likely to slip between camera turns of a
  slow chain), and a stalled camera can't delay the others.
- **Sensitivity presets.** The raw "% change in frame data" number is gone.
  Low / Medium / High presets (vendor-style) map to thresholds measured on
  real feeds: a quiet scene drifts ≤1.3%, a person crossing shifts the
  compressed frame ~4%. High = 2%, Medium = 3%, Low = 5%. An existing
  numeric `alertThreshold` setting migrates to the nearest preset.
- Settings view: sensitivity is a three-way segmented control; poll and
  cooldown keep numeric fields aligned with the manifest schema.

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
