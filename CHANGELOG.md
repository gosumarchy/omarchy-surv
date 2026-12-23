# Changelog

All notable changes to Surv follow [Keep a Changelog](https://keepachangelog.com/)
and versioning follows [Semantic Versioning](https://semver.org/).

## 1.4.2 — 2026-12-23

Security review follow-ups (marketplace reviewer findings).

### Fixed

- **Live-route collisions between camera names.** The virtual stream name
  was a sanitize-only slug, so distinct camera names differing solely in
  punctuation (`Front balcony` vs `Front/balcony`) would share one go2rtc
  route: a subscription could read one camera while attributing motion to
  the other, and unwatching either deleted the shared route. Route names
  now carry a stable hash of the exact camera name.
- **Xiaomi allowlist strictening.** URL validation now parses the real
  hostname between the scheme and the first path/query/fragment/port
  delimiter, and rejects control characters, whitespace, backslashes, and
  embedded credentials outright — closing string-fragment bypasses such as
  `evil.com\u0000.xiaomi.com`.
- **QR image redirects are policy-checked.** The Image loader follows
  redirects that QML cannot observe, so the QR URL is now pre-flighted
  with curl: it reaches the Image loader only when the full redirect chain
  ends with 200 on an allowlisted Xiaomi host.

## 1.4.1 — 2026-12-23

### Fixed

- **Surv's internal helper streams appeared as cameras.** Live motion
  detection registers virtual streams (`surv-live-<cam>`) in go2rtc; the
  "import streams from go2rtc" pass then added them back into the camera
  list, so they showed up in the panel as removable phantom cameras —
  deleting one just made the detector re-register it. Import now skips any
  `surv-live-*`/`surv-test*` stream, and such names are also filtered when
  loading persisted state, cleaning up already-affected configs.

## 1.4.0 — 2026-12-21

Motion alerts arrive in ~1–2 seconds instead of ~8–15.

### Added

- **Live stream detection.** For every camera with alerts on, Surv now
  registers a transcoded MJPEG virtual stream in go2rtc
  (`ffmpeg:<rtsp-hub-url>#video=mjpeg`) and keeps one persistent
  subscription open. Each frame's `Content-Length` is a motion sample, so
  alerts fire seconds after movement starts — the same class of latency as
  the vendor phone app — instead of waiting for the next snapshot poll plus
  its GOP wait. Measured cost: ~5% CPU per camera on this machine; go2rtc
  handles H265 decode efficiently. A 45 s post-connect warm-up seeds the
  baseline silently, so producer startup bursts and viewer churn (mpv
  joining/leaving) can't fabricate alerts.
- `alertLive` setting (default on): toggles subscriptions; the batch
  snapshot differ keeps covering cameras whose subscription is unhealthy.
- Settings diagnostics now show each camera's sampler: `[live]` or `[poll]`.

### Changed

- Live sampling runs at ~1 s per point, so its baseline blends at 0.015 per
  sample (quiet scenes measured ≤ 0.6% deviation; every preset threshold is
  above that).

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
