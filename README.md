# omarchy-surv

**Surv** — a surveillance camera viewer for the [Omarchy](https://omarchy.org)
bar. Watch any RTSP camera plus Xiaomi/Mi Home cloud cameras from a single bar
widget: live feeds, snapshot thumbnails, QR cloud sign-in, and in-panel camera
management.

The repo **is** the plugin: `manifest.json` and `CameraWidget.qml` live at the
root, exactly where `omarchy plugin add` expects them.

![Surv panel](preview.png)

## What you get

- A bar widget (`gosumarchy.surv`) with a camera glyph; the tooltip reports
  how many feeds are live. Click opens the surveillance panel.
- **Any RTSP camera** — point it at an RTSP URL and Surv streams it through
  go2rtc.
- **Xiaomi / Mi Home cloud cameras** — QR sign-in (no browser, no password
  entry) plus the micam cloud relay, so feeds work across WiFi extenders and
  NAT.
- go2rtc as the stream hub, so RTSP and snapshot (JPEG thumbnail) APIs feed
  the panel.
- Full camera management in the panel: add, edit, delete, reorder, discover
  cloud devices, open a live feed in mpv.

## Dependencies

Surv orchestrates a few external tools you install yourself the usual way on
Arch; the plugin never installs software, never asks for elevated access, and
never runs content it downloads. It shows clear guidance for anything missing
and never dies silently.

| Tool     | Needed for                                     | Where it comes from              |
| -------- | ---------------------------------------------- | -------------------------------- |
| `go2rtc` | Stream hub (RTSP + snapshot API), **required** | the AUR package `go2rtc`         |
| `mpv`    | Fullscreen live view                           | the `extra` repo package `mpv`   |
| `micam`  | Xiaomi cloud relay (optional)                  | built from source, see below     |

`micam` is optional, only for Xiaomi models that lack LAN RTSP. Build it from
a pinned checkout of its repository when the panel's setup hint asks for it —
the panel itself prints the exact steps. Install it as a per-device template
unit (`micam@<did>.service`) with `Restart=always`: the cameras drop their
P2P sessions whenever they please, and micam exits cleanly when that happens
— an `on-failure` policy would leave the stream dead.

- **Runtime:** Omarchy 4+ (Quickshell shell + plugin system).
- The go2rtc API is used only on `127.0.0.1`, and only its loopback port.
- Sign-in credentials are passed to helpers via stdin (never visible in `ps`)
  and stored with owner-only permissions (`0700` dir, `0600` file).
- QR sign-in downloads nothing to disk; outbound follow-up URLs are restricted
  to `https://*.xiaomi.com`.
- Every network fetch is capped in both bytes and seconds, so no response can
  grow shell memory.
- The local event socket accepts alerts only for configured cameras the user
  opted in to watch; event names are sanitized before any display.

## Install

```bash
omarchy plugin add https://github.com/gosumarchy/omarchy-surv --enable
```

Then open the panel and add cameras. Cloud cameras are discovered via the
Xiaomi QR sign-in; RTSP cameras just need a name and URL. Configure the refresh
interval and cloud region under Setup > Bar > Surv.

## Remove

```bash
omarchy plugin remove gosumarchy.surv
```

This takes the widget off the bar and uninstalls the plugin. It never deletes
your camera configuration without asking.

## Camera settings

Surv stores its state in the bar layout entry (in `~/.config/omarchy/shell.json`)
under the `gosumarchy.surv` id:

```json
{
  "id": "gosumarchy.surv",
  "refreshIntervalSec": 30,
  "region": "de",
  "cameras": [
    { "name": "Garden", "url": "rtsp://127.0.0.1:8554/Garden",
      "thumbnailUrl": "http://127.0.0.1:1984/api/frame.jpeg?src=Garden" }
  ]
}
```

`name` and `url` are required per camera; `did` / `model` / `thumbnailUrl` are
used for Xiaomi cloud cameras.

## Multi-vendor support

Surv treats **go2rtc as the vendor boundary**: every camera, regardless of
brand, is registered with the local go2rtc hub via a source string
(`PUT /api/streams?name=…&src=…`), and the panel always plays and snapshots
by that name. Adding a vendor means adding a go2rtc source, not Surv code.

The Add Camera form has three providers:

| Provider   | Fields                        | Works with |
| ---------- | ----------------------------- | ---------- |
| Xiaomi QR  | Device ID + Model             | Mi Home ecosystem cameras: QR account sign-in + micam relay for cameras without LAN RTSP (TUTK P2P). In-panel discovery from the cloud account. |
| RTSP       | RTSP URL (+ optional snapshot)| Any camera exposing LAN RTSP after its app's QR pairing: **Reolink, Hikvision, Dahua, Amcrest, TP-Link Tapo/Kasa, Imou, Uniview**… |
| go2rtc     | Any go2rtc source string      | Cloud-locked brands go2rtc reverse-engineered: **Tuya/Smart Life** (`tuya:`), **Wyze** (`wyze:`), **Ring** (`ring:`), **Google Nest** (`nest:`), **Apple HomeKit cameras — Aqara, Eufy, Eve** (`homekit:`), **Roborock** (`roborock:`), **DoorBird** (`doorbird:`), **Hikvision ISAPI** (`isapi:`), **Dahua DVRIP** (`dvrip:`), **Home Assistant imports** (`has:`) — plus `onvif://` discovery and `ffmpeg:` fallback. |

Two-way audio works through go2rtc on the brands it supports (xiaomi, tuya,
wyze, tapo, ring, isapi, dvrip, roborock, doorbird, webrtc).

### QR-pairing and what "supports QR login" means here

Most camera vendors use a QR code to pair the *device* to your *vendor app*
(Tapo, Kasa, Tuya/Smart Life, Imou, Reolink, Eufy, Wyze, Ring, Aqara…). That
pairing happens in the vendor's own app; afterwards Surv reaches the camera
through whichever path it exposes:

1. **Pairing exposes LAN RTSP** (Tapo, Reolink, Hikvision, Dahua, Imou, …) →
   add as the **RTSP** provider. Nothing else needed.
2. **Cloud-only, go2rtc-native protocol** (Tuya, Wyze, Ring, Nest, HomeKit
   cameras, Roborock) → add as the **go2rtc** provider with that source
   scheme (credentials per go2rtc's docs for the source).
3. **Cloud-only, community bridge** (Eufy → `eufy-security-mqtt`, Ring →
   `ring-mqtt`) → run the bridge and add its published RTSP/WebRTC as a
   **go2rtc** source.
4. **Xiaomi / Mi Home** — the native first-class flow, with in-panel QR
   *account* sign-in (micam), because many Xiaomi models lack LAN RTSP.

## Alerts (motion / person sounds)

Opt-in via the bell button in the panel footer (or Setup > Bar > Surv), then
per-camera with the bell on each row or in the Add form. The header **gear**
opens an in-panel *Alerts & Sounds* view for sound paths (with preview), poll
interval, sensitivity, cooldown, notifications and the Frigate URL — no need
to leave the panel. Each event kind has its **own sound** (default:
freedesktop `bell.oga` for motion, `dialog-warning.oga` for person).

Four ways events reach Surv:

1. **Live stream subscription** (default, `alertLive`) — for every
   alert-enabled camera, Surv registers a transcoded MJPEG virtual stream in
   go2rtc (`ffmpeg:…#video=mjpeg`) and subscribes to it persistently. Each
   frame's byte size is a motion sample, so alerts arrive ~1–2 s after
   movement starts — vendor-app class latency. Costs ~5% CPU per camera; a
   45 s warm-up after every (re)connect means producer startup can never
   fabricate an alert.
   *(Internal `surv-live-*` streams are Surv's own machinery and never
   appear as cameras.)*

2. **Built-in motion differ (poll fallback)** — if a subscription is
   unhealthy or `alertLive` is off, Surv falls back to snapshot polling:
   periodic go2rtc frame fetches (`width=320` re-encode) compared by
   **compressed byte size** against a slowly blended baseline. A static
   scene repeats within ~1.3%, movement shifts entropy several percent.
3. **Frigate events** — set the optional `frigateUrl` and Surv polls
   `/api/events`, mapping real `person` / `sound` / `motion` labels to the
   matching sounds. Cameras must carry the same name in Surv and Frigate.
4. **Event socket** — anything local can fire a named event:
   ```bash
   echo "person Front balcony" | socat - UNIX-CONNECT:"$XDG_RUNTIME_DIR/omarchy-surv-events.sock"
   ```
   Protocol: `<motion|person|sound> <camera name>` per line. Only configured
   cameras with per-camera alerts enabled fire; other names are rejected.
   (Falls back to `~/.cache/omarchy-surv-events.sock` when
   `$XDG_RUNTIME_DIR` is unset.) Home Assistant `shell_command`s and camera
   push automations plug in here. Quick manual checks:
   `omarchy-shell gosumarchy.surv testPerson` / `testMotion`.

Settings: `alertsEnabled` (master switch), `alertLive` (live subscriptions vs
polling), `alertPollSec` (fallback poll cadence),
`alertSensitivity` (`low` = 5%, `medium` = 3%, `high` = 2% change in
compressed frame size; measured on real feeds: quiet scenes drift ≤1.3%,
a person crossing shifts ~4%), `alertCooldownSec` (per camera+kind),
`soundMotion`, `soundPerson`, `alertsNotify`, `frigateUrl`.
Event sources are treated as untrusted input: names are sanitized and cameras
must be opted-in to fire.

## Languages

Catalogs ship for English, German, Spanish, Brazilian Portuguese, and Danish,
and follow the language picked under Setup > Region > Language live. Any other
language falls back to English per string — contribute a file in `i18n/`
(Omarchy's locale list: `default/i18n/locales.json`).

## Repo layout

| Path                  | Role                                                |
| --------------------- | --------------------------------------------------- |
| `manifest.json`       | Omarchy plugin manifest (schema v1, `bar-widget`)   |
| `CameraWidget.qml`    | The widget, panel, QR sign-in, and go2rtc orchestration |
| `preview.png`         | Screenshot used by the README and the plugin marketplace |
| `omarchy-cameras.svg` | Panel branding graphic                              |
| `i18n/`               | UI strings per language (en, de, es, pt-BR, da)     |
| `CHANGELOG.md`        | Notable changes per release                         |
| `LICENSE`             | MIT                                                 |

## License

MIT
