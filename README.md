# omarchy-surv

**Surv** — a surveillance camera viewer for the [Omarchy](https://omarchy.org)
bar. Watch any RTSP camera plus Xiaomi/Mi Home cloud cameras from a single bar
widget: live feeds, snapshot thumbnails, QR cloud sign-in, and in-panel camera
management.

The repo **is** the plugin: `manifest.json` and `CameraWidget.qml` live at the
root, exactly where `omarchy plugin add` expects them.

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

Surv orchestrates a few external tools. It shows clear guidance for anything
missing and never dies silently:

| Tool         | Needed for                                   | Install                         |
| ------------ | -------------------------------------------- | ------------------------------- |
| `go2rtc`     | Stream hub (RTSP + snapshot API), **required** | `omarchy install` / their GitHub |
| `mpv`        | Fullscreen live view                         | `sudo pacman -S mpv`            |
| `micam`      | Xiaomi cloud relay (optional)                | bundled helper path             |

- **Runtime:** Omarchy 4+ (Quickshell shell + plugin system).
- go2rtc API is used only on `127.0.0.1`; credentials are passed via stdin
  (never in `ps`); temp files live under `$XDG_RUNTIME_DIR` (mode 0700).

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

## Multi-vendor roadmap

Xiaomi cloud is the first fully integrated vendor. Surv's design is
source-agnostic — everything becomes an RTSP stream in go2rtc — so adding a
vendor mostly means "get an RTSP URL." Planned adapters:

- **Generic RTSP / ONVIF** — works today with any camera that exposes RTSP.
- **Reolink, Hikvision, Dahua, Amcrest, Tapo** — native RTSP; add by URL
  (ONVIF auto-discovery proposed).
- **Wyze** — via `go2rtc`'s `wyze:` source (ffmpeg/API bridge).
- **Frigate / Home Assistant** — pull streams from a Frigate or HA media
  source and surface them as cameras.

See the [issue tracker](https://github.com/gosumarchy/omarchy-surv/issues) to
track or request a vendor.

## Repo layout

| Path                | Role                                                |
| ------------------- | --------------------------------------------------- |
| `manifest.json`     | Omarchy plugin manifest (schema v1, `bar-widget`)   |
| `CameraWidget.qml`  | The widget, panel, QR sign-in, and go2rtc orchestration |
| `omarchy-cameras.svg` | Panel branding graphic                            |
| `i18n/en.json`      | UI strings; add more language files alongside       |
| `LICENSE`           | MIT                                                 |

## License

MIT
