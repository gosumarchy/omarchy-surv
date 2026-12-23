// Camera Widget for Omarchy
// - QR sign-in with Xiaomi cloud (no browser)
// - micam cloud relay (works across WiFi extenders / NAT)
// - go2rtc as stream hub (RTSP + snapshot API)
// - Full camera management: add / edit / delete / reorder
//
// Security notes:
//  * Credentials are written via stdin (never appear in `ps`) and stored in
//    ~/.micam/credentials.json with 0700/0600 modes.
//  * QR sign-in downloads nothing to disk: the QR image is an Image{} network
//    source, and the session-token header is read from `curl -D -` stdout.
//  * Outbound follow-up URLs (QR image / poll / redirect) are allowlisted to
//    https *.xiaomi.com, so a hostile response can't pivot the plugin.
//  * Only 127.0.0.1 go2rtc endpoints and account.xiaomi.com are contacted;
//    every curl uses a byte cap and a time cap.
//  * The local event socket fires alerts only for configured cameras with
//    per-camera alerts enabled, and names are sanitized before display.

import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "gosumarchy.surv"

  // === THEME ===
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color accent: Commons.Color.accent
  readonly property color urgent: Commons.Color.urgent
  readonly property color warn: "#e8a33d"
  readonly property color ok: "#5cb85c"
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // === CONFIG ===
  readonly property int refreshIntervalSec: Math.max(10, setting("refreshIntervalSec", 30))
  readonly property string go2rtcApiUrl: "http://127.0.0.1:1984/api"
  readonly property string go2rtcRtspBase: "rtsp://127.0.0.1:8554/"
  readonly property string go2rtcWebUrl: "http://127.0.0.1:1984"
  readonly property string go2rtcServiceName: "go2rtc"
  readonly property var regions: ["de", "cn", "us", "sg", "ru", "tw", "i2"]

  // === ALERTS ===
  // Master switch is opt-in; sounds come from the freedesktop theme by
  // default and are editable in the panel's settings view. Events reach the
  // plugin from three sources: the built-in snapshot motion-differ (works on
  // any streamed camera, incl. Xiaomi), the Frigate events API (real person/
  // motion/sound labels), and the event socket under $XDG_RUNTIME_DIR.
  property bool alertsEnabled: setting("alertsEnabled", false) === true
  property int alertPollSec: Math.max(5, setting("alertPollSec", 10))
  // Vendor-style sensitivity presets instead of a raw percentage: measured
  // on live feeds, a quiet scene drifts <= 1.3% and a person crossing
  // reaches ~4%, so high=2 catches people while staying above the noise
  // floor, medium=3 balances, low=5 is big-motion-only. A legacy numeric
  // alertThreshold migrates to the nearest preset.
  property string alertSensitivity: sensitivityFromSettings()
  readonly property int alertThreshold: alertSensitivity === "high" ? 2
      : (alertSensitivity === "low" ? 5 : 3)
  function sensitivityFromSettings() {
    var s = String(setting("alertSensitivity", "")).toLowerCase()
    if (s === "low" || s === "medium" || s === "high") return s
    var n = clampInt(setting("alertThreshold", 3), 1, 20)
    return n <= 2 ? "high" : (n <= 4 ? "medium" : "low")
  }
  property int alertCooldownSec: Math.max(5, setting("alertCooldownSec", 120))
  property string frigateUrl: validFrigateUrl(setting("frigateUrl", ""))
  function validFrigateUrl(v) {
    // Only http(s) origins are probed; a malformed setting must not become
    // an arbitrary request target (file://, gopher://, …).
    var s = String(v || "").trim().replace(/\/+$/, "")
    return /^https?:\/\/[^\s]+$/.test(s) ? s : ""
  }
  property string soundMotion: String(setting("soundMotion",
    "/usr/share/sounds/freedesktop/stereo/bell.oga"))
  property string soundPerson: String(setting("soundPerson",
    "/usr/share/sounds/freedesktop/stereo/dialog-warning.oga"))
  property bool alertsNotify: setting("alertsNotify", true) === true
  property bool alertLive: setting("alertLive", true) !== false

  property bool settingsOpen: false
  property var alertBaseline: ({})      // camera -> moving-average frame byte size
  property var alertFiredAt: ({})       // camera|kind -> timestamp ms
  property bool alertBusy: false
  // 'real', not 'int': Date.now() exceeds 2^31 in 2026, and an int property
  // truncated the stamp so the watchdog's staleness test was always true —
  // it killed in-flight samples on its next 3s tick, starving the differ.
  property real alertSampleStart: 0
  // Bumped per batch launch. Echoed back in every curl sentinel line
  // (SURVGEN) so a late exit from a watchdog-abandoned batch is identifiable
  // as stale and can never touch the live run's baselines.
  property int alertGen: 0
  property int frigateMaxId: 0          // newest Frigate event id already handled

  // Debounced write-back for in-panel setting edits.
  Timer {
    id: persistDebounce
    interval: 600
    onTriggered: root.persist()
  }
  function settingEdited() {
    persistDebounce.restart()
  }

  // Keep the settings diagnostics line fresh while the view is open.
  Timer {
    interval: 1000
    repeat: true
    running: root.settingsOpen
    onTriggered: root.updateDiag()
  }

  // Watchdog: one bounded batch (curl -m 15) should always finish well
  // inside 25s. If the shell stalls an exit anyway, retire the run: bump
  // alertGen so its late output is recognized as stale, kill the process,
  // and let the next tick sample fresh.
  Timer {
    interval: 3000
    repeat: true
    running: root.alertsEnabled
    onTriggered: {
      if (root.alertBusy && Date.now() - root.alertSampleStart > 25000) {
        console.warn("surv: motion batch timed out")
        root.alertBusy = false
        root.alertGen += 1
        if (alertBatchProc.running)
          alertBatchProc.running = false
      }
    }
  }

  // === STATE ===
  // Surv's own virtual streams (live-detection wrappers, dev leftovers that
  // predate the import filter) must never present as user cameras: filter on
  // load as belt-and-braces alongside importGo2rtcStreams.
  property var cameras: setting("cameras", []).filter(function(c) {
    return !/^surv-(live-|test)/.test(String((c && c.name) || ""))
  })

  property bool go2rtcRunning: false
  property bool go2rtcChecking: false
  property string go2rtcError: ""

  property bool discovering: false
  property string discoverStatus: ""
  property string discoverUserId: ""
  property int discoverRegionIndex: 0
  property var discoveredDevices: []
  property bool showDiscoveryPicker: false

  property var cameraStates: ({})
  property var cameraStateDetail: ({})

  property var editing: null            // { mode, index, name, url, did, model, thumbnailUrl, useCloud }
  property int confirmingDelete: -1     // camera index or -1

  property bool micamInstalled: false
  property bool micamAuthenticated: false
  property bool micamJavaReady: false
  property string micamUserId: ""
  property string micamRegion: setting("region", "de")
  property string micamError: ""
  property var micamServiceStates: ({})  // did -> { active, port }

  property bool qrWaiting: false
  property string qrStatus: ""
  property string qrPollUrl: ""
  property string qrImageUrl: ""
  property int qrPollAttempt: 0

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    refreshAll()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  } else {
    // Closing dismisses transient views; nothing half-edited survives.
    settingsOpen = false
    editing = null
    confirmingDelete = -1
    showDiscoveryPicker = false
  }

  // Kick off status checks once at plugin load.
  Component.onCompleted: {
    deviceIdProc.running = true
    Qt.callLater(function() { root.checkMicamStatus(); root.checkGo2rtcStatus(); root.syncLive() })
  }

  onCamerasChanged: Qt.callLater(function() { root.syncLive() })
  onAlertsEnabledChanged: Qt.callLater(function() { root.syncLive() })
  onAlertLiveChanged: Qt.callLater(function() { root.syncLive() })

  // === PERSISTENCE ===
  function persist() {
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function") {
      var entry = {
        id: root.moduleName, cameras: cameras, region: micamRegion,
        refreshIntervalSec: refreshIntervalSec,
        alertsEnabled: alertsEnabled, alertPollSec: alertPollSec,
        alertSensitivity: alertSensitivity,
        alertThreshold: alertThreshold, alertCooldownSec: alertCooldownSec,
        frigateUrl: frigateUrl, soundMotion: soundMotion,
        soundPerson: soundPerson, alertsNotify: alertsNotify,
        alertLive: alertLive
      }
      root.bar.shell.updateEntryInline(root.moduleName, entry)
    }
  }

  // === ALERT LOGIC ===
  function clampInt(v, lo, hi) {
    var n = parseInt(v, 10)
    if (isNaN(n)) n = lo
    return Math.max(lo, Math.min(hi, n))
  }

  // Camera names arriving from external event sources (Frigate, shell IPC)
  // are untrusted: strip control characters and markup-shapable ones before
  // they reach any text sink or notification.
  function safeCamName(s) {
    var t = String(s || "")
    t = t.replace(/[\u0000-\u001f\u007f]/g, "")
    t = t.replace(/[<>&]/g, "")
    return t.trim().substring(0, 64)
  }

  function eventKey(cam, kind) { return cam + "\u0000" + kind }

  function triggerEvent(cam, kind) {
    var name = safeCamName(cam)
    if (!name) return
    var k = String(kind || "motion")
    if (k !== "person" && k !== "sound") k = "motion"
    if (!alertsEnabled) return

    var now = Date.now()
    var key = eventKey(name, k)
    var last = alertFiredAt[key] || 0
    if (now - last < alertCooldownSec * 1000) {
      console.log("surv: suppressed", k, "on", name, "cooldown",
          Math.round((alertCooldownSec * 1000 - (now - last)) / 1000) + "s left")
      return
    }
    var fired = ({})
    for (var kk in alertFiredAt) fired[kk] = alertFiredAt[kk]
    fired[key] = now
    alertFiredAt = fired
    alertLastEvent = Qt.formatDateTime(new Date(now), "HH:mm") + " · " + k + " · " + name

    // Distinct sound per event kind, via PipeWire.
    var file = (k === "person") ? soundPerson : soundMotion
    if (file.length > 0)
      Quickshell.execDetached(["pw-play", file])

    if (alertsNotify) {
      var title = (k === "person") ? strings.t("notif.person")
          : (k === "sound") ? strings.t("notif.sound") : strings.t("notif.motion")
      Quickshell.execDetached(["omarchy-notification-send", "Surv", title + " — " + name])
    }
  }

  function toggleCameraAlerts(index) {
    var list = cameras.slice()
    if (!list[index]) return
    list[index] = Object.assign({}, list[index], { alerts: list[index].alerts !== true })
    cameras = list
    // Reset baselines so a newly-watched camera calms down from a clean frame.
    var base = ({})
    for (var kk in alertBaseline)
      if (list.some(function(c) { return c.name === kk })) base[kk] = alertBaseline[kk]
    alertBaseline = base
    persist()
  }

  // Motion-differ: one parallel batch (curl -Z) per tick fetches every
  // watched camera at once, so detection lag stays bounded by
  // alertPollSec + one round-trip instead of a chain of serial fetches.
  property var alertBatchNames: []
  property var alertBadStreak: ({})     // camera -> consecutive failed samples
  property var liveSubs: []             // active live subscriptions
  property var alertDiag: ({})         // camera -> { pct, at }
  property string alertLastEvent: ""
  property string diagText: ""

  function updateDiag() {
    var now = Date.now()
    var parts = []
    var watched = cameras.filter(function(c) { return c.alerts === true })
    for (var i = 0; i < watched.length; i++) {
      var n = String(watched[i].name || "")
      var d = alertDiag[n]
      var tag = liveHealthyFor(n) ? "live" : "poll"
      if (d && d.at)
        parts.push(n + " [" + tag + "] " + Commons.I18n.formatNumber(d.pct, 1) + "% "
            + Math.round((now - d.at) / 1000) + "s")
      else
        parts.push(n + " [" + tag + "] —")
    }
    var head = alertsEnabled
        ? (go2rtcRunning ? "differ active • " : "go2rtc down • ")
        : "alerts off"
    diagText = head + parts.join("  ·  ")
        + (alertLastEvent.length > 0 ? "  •  last: " + alertLastEvent : "")
  }

  function alertTick() {
    if (!alertsEnabled || !go2rtcRunning) return
    syncLive()   // cheap reconcile; also covers changes missed by handlers
    var watched = cameras.filter(function(c) {
      return c.alerts === true && c.name && !liveHealthyFor(String(c.name))
    })
    if (watched.length === 0 || alertBusy) return
    var names = []
    for (var i = 0; i < watched.length; i++) names.push(String(watched[i].name))
    alertBatchNames = names
    alertBusy = true
    alertSampleStart = Date.now()
    alertGen += 1
    alertBatchProc.running = true
  }

  // Motion signal = change in the frame's compressed size. A quiet scene
  // repeats within ~1.3% sample to sample (measured on live feeds); a person
  // or object crossing the view changes the JPEG entropy by several percent
  // against a moving-average baseline. Fully Process/curl based: no pixel
  // decoding, so nothing depends on Canvas/scene-graph behavior.
  function processBatch(text) {
    var rows = text.match(/SURVGEN:(\d+) (\d+):(\d+):(\d+)/g) || []
    for (var r = 0; r < rows.length; r++) {
      var m = rows[r].match(/SURVGEN:(\d+) (\d+):(\d+):(\d+)/)
      var gen = parseInt(m[1], 10), idx = parseInt(m[2], 10)
      var size = parseInt(m[3], 10), status = parseInt(m[4], 10)
      if (gen !== alertGen) return    // abandoned run; the live batch owns it
      var name = String(alertBatchNames[idx] || "")
      if (!name) continue
      // curl exits 0 even on HTTP errors: go2rtc answers idle-stream requests
      // with a tiny text body ("stream not found", 404). Those are failed
      // samples, not frames — counting their byte size as a 100% delta fired
      // phantom motion alerts. Require a real 200 response of plausible JPEG
      // size, and skip the sample otherwise (baseline untouched).
      if (isNaN(size) || size < 1024 || status !== 200) {
        console.log("surv: dropped bad sample for", name, "size", size, "status", status)
        // A watched camera producing back-to-back dead samples means its
        // relay died (typically: camera slept, micam exited). Wake it so
        // alerting resumes; micam's own idle-exit keeps this bounded.
        // Three consecutive drops (~30 s) balance fast recovery against
        // briefly-flaky go2rtc responses.
        var streak = (alertBadStreak[name] || 0) + 1
        var st = ({})
        for (var sk in alertBadStreak) st[sk] = alertBadStreak[sk]
        st[name] = streak
        alertBadStreak = st
        if (streak >= 3) {
          var cam = null
          for (var ci = 0; ci < cameras.length; ci++)
            if (String(cameras[ci].name) === name) cam = cameras[ci]
          if (cam && cam.did && micamAuthenticated && !serviceActiveFor(cam.did)) {
            console.log("surv: reviving relay for watched camera", name)
            startMicamService(cam.did, name)
          }
          st = ({})
          for (var sk2 in alertBadStreak) if (sk2 !== name) st[sk2] = alertBadStreak[sk2]
          alertBadStreak = st
        }
        continue
      }
      applyDifferSample(name, size)
    }
  }

  // Warm-up path: track the instantaneous level without firing, so the
  // baseline ends warm-up at the producer's settled value rather than a
  // blend contaminated by startup keyframe bursts (45 s covers rate-control
  // convergence after every (re)connect; producers also churn when viewers
  // like mpv join or leave).
  function warmDifferSample(name, size) {
    if (typeof size !== "number" || size < 1024) return
    var map = ({})
    for (var kk in alertBaseline) map[kk] = alertBaseline[kk]
    map[name] = size
    alertBaseline = map
  }

  // Shared motion math for every sampler backend (batch differ + live
  // subscriptions): deviate the sample's byte size from a slowly blended
  // baseline, alert past the sensitivity preset, and snap the baseline on
  // fire so one burst of movement equals one alert.
  function applyDifferSample(name, size, blend) {
    if (typeof size !== "number" || size < 1024) return
    if (alertBadStreak[name]) {
      var bs = ({})
      for (var bk in alertBadStreak) if (bk !== name) bs[bk] = alertBadStreak[bk]
      alertBadStreak = bs            // good sample clears the streak
    }

    var prev = alertBaseline[name]
    var dev = 0
    if (typeof prev === "number" && prev > 0)
      dev = Math.abs(size - prev) / prev * 100

    var map = ({})
    for (var kk in alertBaseline) map[kk] = alertBaseline[kk]
    if (typeof prev === "number" && prev > 0)
      map[name] = prev + (size - prev) * (blend || 0.12)  // slow drift follows lighting
    else
      map[name] = size                          // seed on first sample
    alertBaseline = map

    var diag = ({})
    for (var dk in alertDiag) diag[dk] = alertDiag[dk]
    diag[name] = { pct: Math.round(dev * 100) / 100, size: size, at: Date.now() }
    alertDiag = diag

    if (typeof prev === "number" && dev >= alertThreshold) {
      console.log("surv: motion", name, "dev", Math.round(dev * 10) / 10 + "%")
      triggerEvent(name, "motion")
      map = ({})
      for (var k2 in alertBaseline) map[k2] = alertBaseline[k2]
      map[name] = size   // snap so one event = one alert
      alertBaseline = map
    }
  }

  function refreshAll() { checkMicamStatus(); checkGo2rtcStatus() }

  // === LIVE SUBSCRIPTIONS ===
  // Per watched camera a persistent MJPEG subscription against a
  // transcoded virtual stream (ffmpeg:<cam>#video=mjpeg): every frame's
  // JPEG byte count is a motion sample, arriving ~1-2 s after movement
  // starts instead of the ~8-15 s snapshot-poll cycle. The batch differ
  // keeps covering cameras whose subscription is unhealthy or when
  // alertLive is off.
  function syncLive() {
    var wanted = []
    if (alertLive && alertsEnabled)
      wanted = cameras.filter(function(c) { return c.alerts === true && c.name })
    for (var i = liveSubs.length - 1; i >= 0; i--) {
      var sub = liveSubs[i]
      if (!wanted.some(function(c) { return String(c.name) === sub.camName })) {
        liveSubs.splice(i, 1)
        sub.shutdown()
      }
    }
    liveSubs = liveSubs.slice()
    for (var j = 0; j < wanted.length; j++) {
      var nm = String(wanted[j].name)
      var have = false
      for (var k = 0; k < liveSubs.length; k++)
        if (liveSubs[k].camName === nm) have = true
      if (!have) {
        var obj = liveComp.createObject(root, { camName: nm })
        liveSubs.push(obj)
        obj.connect()
      }
    }
    liveSubs = liveSubs.slice()
  }

  // djb2 over the exact name; collision-resistant route identity without
  // depending on characters go2rtc or the shell dislike.
  function nameHash(s) {
    var h = 5381
    for (var i = 0; i < s.length; i++) h = ((h * 33) ^ s.charCodeAt(i)) >>> 0
    return h.toString(36)
  }

  function liveHealthyFor(name) {
    for (var i = 0; i < liveSubs.length; i++) {
      var s = liveSubs[i]
      if (s.camName === name && Date.now() - s.lastSampleAt < 20000) return true
    }
    return false
  }

  Component {
    id: liveComp
    Item {
      id: self_
      width: 0; height: 0; visible: false
      property string camName: ""
      // Route name must be collision-proof: sanitizing alone would merge
      // distinct camera names ("Front balcony" vs "Front/balcony") onto one
      // go2rtc route, so a stable hash of the exact name is appended.
      readonly property string streamName: "surv-live-" + camName.replace(/[^\w.-]/g, "_") + "-" + root.nameHash(camName)
      property real lastSampleAt: 0
      property real startedAt: 0
      property int retryAttempt: 0
      property bool stopping: false
      property var bucket: ({ sum: 0, n: 0, t0: 0 })

      function connect() {
        if (!stopping) { self_.startedAt = Date.now(); regProc.running = true }
      }
      function shutdown() {
        stopping = true
        retryTimer.stop()
        if (subProc.running) subProc.running = false
        if (regProc.running) regProc.running = false
        delProc.running = true   // remove the virtual stream from go2rtc
      }
      function feed(size) {
        // Guards: a stray byte sequence inside JPEG entropy can mimic the
        // split marker; implausible part sizes are ignored outright.
        if (size < 1024 || size > 1048576) return
        retryAttempt = 0
        lastSampleAt = Date.now()
        var b = bucket
        var now = Date.now()
        if (!b.t0) b.t0 = now
        b.sum += size; b.n += 1
        if (now - b.t0 < 1000) return
        // A (re)connected producer bursts keyframes and bitrate changes for
        // its first seconds; treat that as warm-up: seed the baseline only,
        // never fire, for 45 s after each connect.
        if (now - self_.startedAt < 45000) {
          root.warmDifferSample(self_.camName, b.sum / b.n)
        } else {
          // Live cadence ~1 sample/s vs the batch differ's ~10s, so the
          // baseline blends slower (0.015); quiet-scene noise stays <0.6%.
          root.applyDifferSample(self_.camName, b.sum / b.n, 0.015)
        }
        b.sum = 0; b.n = 0; b.t0 = now
      }

      Process {
        id: regProc
        // The source references the camera by its loopback RTSP hub URL:
        // go2rtc rejects ffmpeg source strings containing spaces (camera
        // names like "Front balcony"), and %20-encoding avoids that.
        command: ["curl", "-s", "-m", "8", "-X", "PUT",
                  root.go2rtcApiUrl + "/streams?name=" + encodeURIComponent(self_.streamName)
                  + "&src=" + encodeURIComponent("ffmpeg:" + root.go2rtcRtspBase + encodeURIComponent(self_.camName) + "#video=mjpeg#width=320")]
        onExited: function() { if (!self_.stopping) subProc.running = true }
      }
      Process {
        id: subProc
        // --max-time 1800: a finite lifetime gives a clean reconnect point
        // even on silent half-open relays; retry backoff covers outages.
        command: ["curl", "-Ns", "--max-time", "1800",
                  root.go2rtcApiUrl + "/stream.mjpeg?src=" + encodeURIComponent(self_.streamName)]
        stdout: SplitParser {
          splitMarker: "Content-Length:"
          onRead: function(data) {
            var m = String(data).match(/^ *(\d+)/)
            if (m) self_.feed(parseInt(m[1], 10))
          }
        }
        onExited: function() {
          if (self_.stopping) return
          self_.retryAttempt += 1
          retryTimer.interval = Math.min(60000, 2000 * self_.retryAttempt)
          retryTimer.restart()
        }
      }
      Timer {
        id: retryTimer
        onTriggered: self_.connect()
      }
      Process {
        id: delProc
        command: ["curl", "-s", "-m", "5", "-X", "DELETE",
                  root.go2rtcApiUrl + "/streams?src=" + encodeURIComponent(self_.streamName)]
      }
    }
  }

  // === CAMERA STATE MAP ===
  function setState(streamId, state, detail) {
    var s = Object.assign({}, cameraStates)
    var d = Object.assign({}, cameraStateDetail)
    s[streamId] = state; d[streamId] = detail || ""
    cameraStates = s; cameraStateDetail = d
  }
  function stateOf(id) { return cameraStates[id] || "unknown" }
  function detailOf(id) { return cameraStateDetail[id] || "" }

  // The stream key used inside go2rtc (equals the camera name after
  // encodeURIComponent). Kept in one place so callers never hand-encode.
  function streamIdOf(index) {
    var cam = cameras[index]
    if (!cam) return ""
    var idx = cam.url.lastIndexOf("/")
    return idx === -1 ? cam.name : decodeURIComponent(cam.url.slice(idx + 1))
  }

  // === CAMERA ACTIONS ===
  function openCamera(index) {
    var cam = cameras[index]
    if (!cam) return
    if (!cam.url) { setState(cam.name, "error", "No URL configured"); return }
    if (!cam.did) {
      // Direct RTSP — skip probing, launch straight away
      launchMpv(cam.url); close(); return
    }
    if (!go2rtcRunning) { setState(cam.name, "error", "go2rtc not running"); return }
    var streamId = streamIdOf(index)
    setState(streamId, "probing", "Connecting…")
    probeProc.currentStreamId = streamId
    probeProc.currentDid = cam.did || ""
    probeProc.currentName = cam.name
    probeProc.running = true
  }

  function launchMpv(url) {
    Quickshell.execDetached(["mpv", "--profile=low-latency", "--hwdec=auto",
                              "--rtsp-transport=tcp", "--force-window=yes", "--idle=no", url])
  }

  function refreshSnapshots() {
    go2rtcError = ""
    cameras = cameras.slice()
    refreshAll()
  }

  // === go2rtc ===
  function checkGo2rtcStatus() {
    if (go2rtcChecking) return
    go2rtcChecking = true
    go2rtcError = ""
    go2rtcStatusProc.running = true
  }
  function fetchGo2rtcStreams() { if (go2rtcRunning) go2rtcStreamsProc.running = true }
  function startGo2rtc() { go2rtcStartProc.running = true }
  function openGo2rtcWebUi() { Quickshell.execDetached(["xdg-open", go2rtcWebUrl + "/add.html"]) }

  // === MICAM HELPERS ===
  function checkMicamStatus() { micamStatusProc.running = true }
  function portForDid(did) {
    if (/^\d+$/.test(did)) return 18600 + parseInt(did.slice(-2))
    return 18600 + (did.length % 100)
  }
  function serviceActiveFor(did) {
    var st = micamServiceStates[did]
    return !!(st && st.active)
  }
  function startMicamService(did, streamName) {
    // DIDs are cloud device numbers; relay services are instantiated per
    // DID (micam@<did>), so anything else is rejected before it reaches
    // systemctl or the local port derivation.
    if (!/^\d+$/.test(String(did))) return
    if (streamName) setState(streamName, "probing", "Starting cloud relay…")
    micamStartProc.currentDid = did
    micamStartProc.currentStreamName = streamName
    micamStartProc.running = true
  }
  function onMicamServiceStarted(did, streamName) {
    var states = Object.assign({}, micamServiceStates)
    states[did] = { active: true, port: portForDid(did) }
    micamServiceStates = states
    if (streamName) setState(streamName, "probing", "Relay warming up…")
    checkMicamLiveProc.currentDid = did
    checkMicamLiveProc.currentStreamName = streamName
    checkMicamLiveProc.currentAttempt = 0
    waitLiveTimer.restart()
  }
  function startAllMicamServices() {
    for (var i = 0; i < cameras.length; i++) {
      var cam = cameras[i]
      if (cam.did && !serviceActiveFor(cam.did)) startMicamService(cam.did, cam.name)
    }
  }

  // === CAMERA MANAGEMENT ===
  // Vendor chip templates for the go2rtc provider. go2rtc registers any of
  // these lazily; the reference link in the panel points at the exact source
  // module docs for credential details (some need go2rtc.yaml config).
  readonly property var vendorTemplates: ({
    "RTSP": "rtsp://user:pass@192.168.1.10:554/stream",
    "ONVIF": "onvif://user:pass@192.168.1.10",
    "Tapo": "tapo://user:pass@192.168.1.10",
    "Kasa": "kasa://user:pass@192.168.1.10",
    "Tuya": "tuya:Living room",
    "Wyze": "wyze:Camera 1",
    "Ring": "ring:Device ID",
    "HomeKit": "homekit:Accessory ID",
    "ISAPI": "isapi://user:pass@192.168.1.10",
    "DVRIP": "dvrip://user:pass@192.168.1.10"
  })

  // Provider model — everything ultimately registers as a go2rtc stream:
  //   cloud  Xiaomi Mi Home (DID + micam relay; QR account sign-in)
  //   rtsp   direct RTSP URL on the LAN
  //   source any go2rtc-native scheme (tuya:, wyze:, ring:, homekit:,
  //          nest:, tapo:, kasa:, roborock:, isapi:, dvrip:, onvif:, ...)
  // so QR-paired vendor clouds work wherever go2rtc speaks the protocol.
  function startAddCamera() {
    confirmingDelete = -1
    editing = { mode: "add", name: "", url: "", did: "", model: "", thumbnailUrl: "",
                provider: "cloud", source: "", sourceVendor: "", alerts: true, useCloud: true }
  }
  function startEditCamera(index) {
    var cam = cameras[index]
    if (!cam) return
    confirmingDelete = -1
    var provider = String(cam.provider || (cam.did ? "cloud" : "rtsp"))
    editing = {
      mode: "edit", index: index, provider: provider,
      name: cam.name || "",
      // Raw source wins over the derived hub URL for RTSP cameras.
      url: provider === "rtsp" ? String(cam.source || cam.url || "") : String(cam.url || ""),
      did: cam.did || "", model: cam.model || "",
      thumbnailUrl: cam.thumbnailUrl || "",
      source: cam.source || "",
      sourceVendor: "",
      alerts: cam.alerts === true,
      useCloud: provider === "cloud"
    }
  }
  function cancelEdit() { editing = null }

  function editingValid() {
    if (!editing) return false
    var name = String(editing.name || "").trim()
    if (!name) return false
    var provider = editing.provider || (editing.useCloud ? "cloud" : "rtsp")
    if (provider === "cloud") return /^\d+$/.test(String(editing.did || "").trim())
    if (provider === "source") return String(editing.source || "").trim().length > 0
    return String(editing.url || "").trim().length > 0
  }

  function commitEdit() {
    if (!editing) return
    var name = String(editing.name).trim()
    var provider = editing.provider || (editing.useCloud ? "cloud" : "rtsp")
    var url = String(editing.url || "").trim()
    var did = String(editing.did || "").trim()
    var model = String(editing.model || "").trim()
    var thumb = String(editing.thumbnailUrl || "").trim()
    var source = String(editing.source || "").trim()
    if (!name) return

    // go2rtc source string for this camera, and whether the micam relay
    // (Xiaomi only) needs starting.
    var src = ""
    var camDid = ""
    var camModel = ""
    var camSource = ""
    if (provider === "cloud") {
      if (!/^\d+$/.test(did)) return
      src = "xiaomi://x?did=" + did + (model ? "&model=" + model : "")
      camDid = did
      camModel = model
    } else if (provider === "source") {
      if (!source) return
      src = source
      camSource = source
    } else {
      if (!url) return
      src = url
      camSource = url
      provider = "rtsp"
    }

    // Streams are addressed by name through the go2rtc hub, so snapshots
    // and playback URLs are derived — same for every provider.
    var cam = {
      name: name,
      url: go2rtcRtspBase + encodeURIComponent(name),
      did: camDid,
      model: camModel,
      thumbnailUrl: thumb.length > 0 ? thumb
          : go2rtcApiUrl + "/frame.jpeg?src=" + encodeURIComponent(name),
      provider: provider,
      source: camSource,
      alerts: editing.alerts === true
    }
    var list = cameras.slice()
    var wasAdd = editing.mode === "add"
    if (wasAdd)
      list.push(cam)
    else
      list[editing.index] = cam
    cameras = list
    persist()
    editing = null

    if (go2rtcRunning && src) {
      addStreamProc.currentName = name
      addStreamProc.currentSrc = src
      addStreamProc.currentDid = camDid
      addStreamProc.running = true
    }
  }

  function requestDelete(index) { confirmingDelete = index }
  function cancelDelete() { confirmingDelete = -1 }
  function confirmDelete() {
    if (confirmingDelete < 0) return
    var list = cameras.slice()
    var removed = list.splice(confirmingDelete, 1)[0]
    cameras = list
    persist()
    if (removed) deleteGo2rtcStream(removed.name)
    confirmingDelete = -1
  }

  function moveCamera(index, delta) {
    var target = index + delta
    if (target < 0 || target >= cameras.length) return
    var list = cameras.slice()
    var tmp = list[index]; list[index] = list[target]; list[target] = tmp
    cameras = list
    persist()
  }

  function deleteGo2rtcStream(name) {
    if (!name || !go2rtcRunning) return
    delStreamProc.currentName = name
    delStreamProc.running = true
  }

  // === QR LOGIN ===
  function startQrLogin() {
    qrWaiting = true
    qrStatus = "Requesting QR code…"
    qrPollAttempt = 0
    qrPollUrl = ""; qrImageUrl = ""
    micamError = ""
    qrFetchProc.running = true
  }
  function cancelQrLogin() {
    qrWaiting = false; qrStatus = ""
    qrImageUrl = ""
    if (qrProbeProc.running) qrProbeProc.running = false
    if (qrPollProc.running) qrPollProc.running = false
    if (qrLocationProc.running) qrLocationProc.running = false
  }
  // The login endpoints hand back follow-up URLs (QR image, long-poll,
  // redirect target). Never let a response redirect the plugin off the
  // Xiaomi domain — a bad payload must not become an arbitrary request.
  // Strict parse: reject control characters, whitespace, embedded
  // credentials, and backslashes outright (string-fragment tricks like
  // "evil.com%00.xiaomi.com" must not survive), then check the real
  // hostname between the scheme and the first path/query/fragment/port
  // delimiter.
  function xiaomiUrlAllowed(u) {
    var s = String(u || "")
    if (s.indexOf("https://") !== 0) return false
    if (/[\s\x00-\x1f\x7f\\@]/.test(s)) return false
    var host = s.substring(8).split(/[/?#:]/)[0].toLowerCase()
    return host === "xiaomi.com" || (host.length > 11 && host.endsWith(".xiaomi.com") &&
        /^[a-z0-9.-]+$/.test(host))
  }
  function onQrUrlsReceived(data) {
    if (!data.qr || !data.lp || !xiaomiUrlAllowed(data.qr) || !xiaomiUrlAllowed(data.lp)) {
      qrWaiting = false; qrStatus = ""
      micamError = "QR service refused."
      return
    }
    // The QR image loads through Qt's network stack (Image below), which
    // follows redirects we cannot intercept — so pre-fly the exact URL with
    // curl first: only if the full redirect chain ends 200 on an allowed
    // Xiaomi host do we hand it to the Image loader.
    qrProbeProc.currentUrl = data.qr
    qrProbeProc.running = true
    qrPollUrl = data.lp
    qrStatus = "Scan with your phone…"
    qrPollAttempt = 0
    qrPollProc.running = true
  }
  function onQrImageFailed() {
    if (!root.qrWaiting) return
    root.qrWaiting = false; root.qrStatus = ""
    root.qrImageUrl = ""
    if (qrPollProc.running) qrPollProc.running = false
    root.micamError = "Could not load QR image."
  }
  function onQrPollResult(httpCode, body) {
    if (!qrWaiting) return
    if (httpCode === 200 && body.length > 0) {
      try {
        var data = JSON.parse(body)
        if (data.ssecurity && data.userId && data.passToken && data.location) {
          if (!xiaomiUrlAllowed(data.location)) {
            qrWaiting = false; qrStatus = ""
            micamError = "QR service refused."
            return
          }
          qrStatus = "Fetching session token…"
          qrLocationProc.currentUserId = String(data.userId)
          qrLocationProc.currentPassToken = data.passToken
          qrLocationProc.currentSsecurity = data.ssecurity
          qrLocationProc.currentLocation = data.location
          qrLocationProc.running = true
          return
        }
      } catch (e) {}
    }
    qrPollAttempt++
    if (qrPollAttempt > 30) {
      qrWaiting = false; qrStatus = ""
      qrImageUrl = ""
      micamError = "QR expired. Try again."
      return
    }
    qrPollProc.running = true
  }
  function onQrCredentialsReady(userId, ssecurity, passToken, serviceToken) {
    if (!serviceToken) {
      qrWaiting = false; qrStatus = ""
      micamError = "Login succeeded but serviceToken missing."
      return
    }
    qrWaiting = false
    qrImageUrl = ""
    qrStatus = "Saving credentials…"
    micamUserId = String(userId)
    var deviceId = qrDeviceId()
    var json = JSON.stringify({
      user: String(userId),
      region: micamRegion,
      deviceId: deviceId,
      userId: String(userId),
      ssecurity: ssecurity,
      serviceToken: serviceToken,
      passToken: passToken
    })
    writeCredsProc.payload = json
    writeCredsProc.stdinEnabled = true
    writeCredsProc.running = true
  }

  // Session device id comes from /dev/urandom (read once at plugin load) so
  // it is CSPRNG-backed; Math.random is a fallback only if the read failed.
  property string _deviceIdHex: ""
  property string _deviceIdCache: ""
  Process {
    id: deviceIdProc
    command: ["bash", "-c", "od -An -tx1 -N16 /dev/urandom | tr -d ' \\n'"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      if (code === 0) root._deviceIdHex = String(stdout.text).trim().toLowerCase()
    }
  }
  function qrDeviceId() {
    if (_deviceIdCache) return _deviceIdCache
    var chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    var s = ""
    for (var i = 0; i + 1 < _deviceIdHex.length && s.length < 16; i += 2)
      s += chars.charAt(parseInt(_deviceIdHex.substr(i, 2), 16) % chars.length)
    for (var j = s.length; j < 16; j++) s += chars.charAt(Math.floor(Math.random() * chars.length))
    _deviceIdCache = s
    return s
  }

  function onCredentialsWritten(success) {
    qrStatus = ""
    if (success) {
      micamAuthenticated = true
      micamError = ""
      refreshAll()
      startAllMicamServices()
    } else {
      micamError = "Failed to write credentials file."
    }
  }

  // === DISCOVERY ===
  function discoverCameras() {
    if (discovering) return
    discovering = true
    discoverStatus = "Reading accounts…"
    discoveredDevices = []
    discoverRegionIndex = 0
    discoverUserId = ""
    listAccountsProc.running = true
  }
  function onAccountsListed(accounts) {
    if (!Array.isArray(accounts) || accounts.length === 0) {
      discovering = false
      go2rtcError = "No Xiaomi accounts in go2rtc. Sign in via the Web UI once, or use QR above."
      return
    }
    discoverUserId = String(accounts[0])
    if (!micamUserId) micamUserId = discoverUserId
    discoverRegionIndex = 0
    tryNextRegion()
  }
  function tryNextRegion() {
    if (discoverRegionIndex >= regions.length) { finishDiscovery(); return }
    var region = regions[discoverRegionIndex]
    discoverStatus = "Scanning " + region + "…"
    listDevicesProc.currentUserId = discoverUserId
    listDevicesProc.currentRegion = region
    listDevicesProc.running = true
  }
  function onDevicesListed(devices) {
    if (devices.length > 0) {
      var merged = discoveredDevices.slice()
      for (var i = 0; i < devices.length; i++) merged.push(devices[i])
      discoveredDevices = merged
      finishDiscovery()
    } else {
      discoverRegionIndex++
      tryNextRegion()
    }
  }
  function finishDiscovery() {
    discovering = false
    discoverStatus = ""
    if (discoveredDevices.length === 0) {
      go2rtcError = "No Xiaomi cameras found. Check your account has cameras."
      return
    }
    showDiscoveryPicker = true
  }
  function extractDid(url) { var m = String(url).match(/[?&]did=(\d+)/); return m ? m[1] : "" }
  function extractModel(url) { var m = String(url).match(/[?&]model=([^&]+)/); return m ? decodeURIComponent(m[1]) : "" }

  function cameraAlreadyHasDid(did) {
    if (!did) return false
    for (var i = 0; i < cameras.length; i++) if (cameras[i].did === did) return true
    return false
  }

  function pickDiscoveredDevice(device) {
    var did = extractDid(device.url)
    if (!did || cameraAlreadyHasDid(did)) { showDiscoveryPicker = false; return }
    var name = device.name || ("Camera " + did)
    var cam = {
      name: name,
      url: go2rtcRtspBase + encodeURIComponent(name),
      did: did,
      model: extractModel(device.url),
      thumbnailUrl: go2rtcApiUrl + "/frame.jpeg?src=" + encodeURIComponent(name)
    }
    var list = cameras.slice(); list.push(cam)
    cameras = list; persist()
    addStreamProc.currentName = name
    addStreamProc.currentSrc = device.url
    addStreamProc.currentDid = did
    addStreamProc.running = true
    showDiscoveryPicker = false
    discoveredDevices = []
  }

  function addAllNewDiscovered() {
    var added = 0
    for (var i = 0; i < discoveredDevices.length; i++) {
      var dev = discoveredDevices[i]
      var did = extractDid(dev.url)
      if (!did || cameraAlreadyHasDid(did)) continue
      var name = dev.name || ("Camera " + did)
      cameras.push({
        name: name,
        url: go2rtcRtspBase + encodeURIComponent(name),
        did: did,
        model: extractModel(dev.url),
        thumbnailUrl: go2rtcApiUrl + "/frame.jpeg?src=" + encodeURIComponent(name)
      })
      var u = go2rtcApiUrl + "/streams?name=" + encodeURIComponent(name) + "&src=" + encodeURIComponent(dev.url)
      Quickshell.execDetached(["curl", "-s", "-m", "5", "-X", "PUT", u])
      if (micamAuthenticated) startMicamService(did, name)
      added++
    }
    if (added > 0) persist()
    cameras = cameras.slice()
    showDiscoveryPicker = false
    discoveredDevices = []
    fetchGo2rtcStreams()
  }

  function importGo2rtcStreams(streams) {
    var existing = {}
    for (var i = 0; i < cameras.length; i++) existing[cameras[i].name] = true
    var newList = cameras.slice()
    var changed = false

    for (var j = 0; j < streams.length; j++) {
      var s = streams[j]
      // Never import Surv's own virtual streams into the camera list.
      if (/^surv-(live-|test)/.test(String(s.id || ""))) continue
      var producers = s.producerUrl ? [{url: s.producerUrl}] : []
      var did = "", model = ""
      if (producers.length > 0) {
        did = extractDid(producers[0].url)
        model = extractModel(producers[0].url)
      }
      // Preserve existing DID when URL no longer reveals it
      var existingCam = null
      var existingIdx = -1
      for (var k = 0; k < newList.length; k++) {
        if (newList[k].name === s.id) { existingCam = newList[k]; existingIdx = k; break }
      }
      if (existingCam) {
        var effDid = did || existingCam.did || ""
        var effModel = model || existingCam.model || ""
        if (effDid !== (existingCam.did || "") || effModel !== (existingCam.model || "")) {
          newList[existingIdx] = Object.assign({}, existingCam, { did: effDid, model: effModel })
          changed = true
        }
      } else {
        newList.push({
          name: s.id,
          url: go2rtcRtspBase + encodeURIComponent(s.id),
          did: did, model: model,
          thumbnailUrl: go2rtcApiUrl + "/frame.jpeg?src=" + encodeURIComponent(s.id)
        })
        changed = true
      }
    }
    cameras = newList
    if (changed) persist()
  }

  // === TIMERS ===
  Timer {
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: true
    triggeredOnStart: true
    onTriggered: { root.checkGo2rtcStatus(); root.checkMicamStatus() }
  }
  Timer {
    id: waitLiveTimer
    interval: 3000
    onTriggered: checkMicamLiveProc.running = true
  }

  // === PROCESSES ===
  Process {
    id: go2rtcStatusProc
    command: ["systemctl", "--user", "is-active", go2rtcServiceName]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      go2rtcChecking = false
      var was = go2rtcRunning
      go2rtcRunning = (exitCode === 0)
      if (go2rtcRunning) fetchGo2rtcStreams()
      else if (was) go2rtcError = "go2rtc stopped running"
    }
  }

  Process {
    id: go2rtcStreamsProc
    command: ["curl", "-s", "-m", "5", "--max-filesize", "262144", go2rtcApiUrl + "/streams"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) { go2rtcError = "go2rtc API unavailable"; go2rtcRunning = false; return }
      try {
        var data = JSON.parse(String(stdout.text))
        var list = []
        for (var k in data) if (data.hasOwnProperty(k)) {
          var prod = (data[k].producers || [])[0]
          list.push({ id: k, producerUrl: prod ? prod.url : "" })
        }
        go2rtcError = ""
        importGo2rtcStreams(list)
      } catch (e) { go2rtcError = "Failed to parse go2rtc response" }
    }
  }

  Process {
    id: go2rtcStartProc
    command: ["systemctl", "--user", "start", go2rtcServiceName]
    onExited: function(exitCode) {
      if (exitCode === 0) Qt.callLater(function() { Qt.callLater(function() { checkGo2rtcStatus() }) })
      else go2rtcError = "Failed to start go2rtc. Check: systemctl --user status go2rtc"
    }
  }

  Process {
    id: listAccountsProc
    command: ["curl", "-s", "-m", "10", "--max-filesize", "262144", go2rtcApiUrl + "/xiaomi"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode === 0) {
        try { onAccountsListed(JSON.parse(String(stdout.text))) }
        catch (e) { discovering = false; go2rtcError = "Failed to read accounts" }
      } else { discovering = false; go2rtcError = "go2rtc API unavailable" }
    }
  }

  Process {
    id: listDevicesProc
    property string currentUserId: ""
    property string currentRegion: ""
    command: ["curl", "-s", "-m", "15", "--max-filesize", "524288",
              go2rtcApiUrl + "/xiaomi?id=" + encodeURIComponent(currentUserId) + "&region=" + currentRegion]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) { onDevicesListed([]); return }
      try {
        var t = String(stdout.text).trim()
        if (!t || t === "no sources") { onDevicesListed([]); return }
        var data = JSON.parse(t)
        onDevicesListed(data.sources || [])
      } catch (e) { onDevicesListed([]) }
    }
  }

  Process {
    id: addStreamProc
    property string currentName: ""
    property string currentSrc: ""
    property string currentDid: ""
    command: {
      var u = go2rtcApiUrl + "/streams?name=" + encodeURIComponent(currentName) + "&src=" + encodeURIComponent(currentSrc)
      return ["curl", "-s", "-m", "10", "-X", "PUT", u]
    }
    onExited: function() {
      fetchGo2rtcStreams()
      if (micamAuthenticated && currentDid) startMicamService(currentDid, currentName)
    }
  }

  Process {
    id: delStreamProc
    property string currentName: ""
    command: {
      var u = go2rtcApiUrl + "/streams?src=" + encodeURIComponent(currentName)
      return ["curl", "-s", "-m", "5", "-X", "DELETE", u]
    }
  }

  Process {
    id: probeProc
    property string currentStreamId: ""
    property string currentDid: ""
    property string currentName: ""
    command: ["curl", "-s", "-m", "15", "--max-filesize", "262144",
              go2rtcApiUrl + "/streams?src=" + encodeURIComponent(currentStreamId) + "&video=all&audio=all"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      var streamId = currentStreamId
      var text = String(stdout.text)
      try {
        var data = JSON.parse(text)
        var producers = data.producers || []
        var hasMedia = producers.some(function(p) { return p.medias && p.medias.length > 0 })
        if (exitCode === 0 && hasMedia) {
          setState(streamId, "online", "Connected")
          launchMpv(go2rtcRtspBase + encodeURIComponent(streamId))
          close()
          return
        }
      } catch (e) {}

      // Probe failed. If we have a DID and micam is authenticated, spin up the relay.
      if (currentDid && micamAuthenticated) {
        if (!serviceActiveFor(currentDid)) {
          checkMicamLiveProc.retried = false   // fresh user open gets its own retry budget
          startMicamService(currentDid, streamId)
        } else {
          setState(streamId, "probing", "Relay warming up…")
          checkMicamLiveProc.currentDid = currentDid
          checkMicamLiveProc.currentStreamName = streamId
          checkMicamLiveProc.currentAttempt = 0
          checkMicamLiveProc.retried = false   // fresh user open gets its own retry budget
          waitLiveTimer.restart()
        }
        return
      }
      setState(streamId, "error", classifyProbeFailure(exitCode, text))
    }
  }

  function classifyProbeFailure(code, text) {
    if (code === 28) return "Timeout — camera unreachable"
    if (text.indexOf("i/o timeout") !== -1) return "Relay unavailable — click Sign in"
    if (text.indexOf("no producer") !== -1) return "Stream has no producer"
    return "Could not connect. Run Discover Cameras."
  }

  Process {
    id: micamStatusProc
    command: ["bash", "-c",
              "jar=0; cre=0; java=0; user=''; " +
              "[ -f \"$HOME/.local/bin/micam.jar\" ] && jar=1; " +
              "[ -f \"$HOME/.micam/credentials.json\" ] && cre=1; " +
              "[ -x \"$HOME/.local/share/mise/installs/java/latest/bin/java\" ] && java=1; " +
              "if [ -f \"$HOME/.micam/credentials.json\" ] && command -v jq >/dev/null; then " +
              "  user=$(jq -r '.userId // \"\"' \"$HOME/.micam/credentials.json\" 2>/dev/null); " +
              "fi; " +
              "echo \"jar=$jar auth=$cre java=$java user=$user\""]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function() {
      var out = String(stdout.text).trim()
      var m
      if ((m = out.match(/jar=(\d)/))) micamInstalled = m[1] === "1"
      if ((m = out.match(/auth=(\d)/))) micamAuthenticated = m[1] === "1"
      if ((m = out.match(/java=(\d)/))) micamJavaReady = m[1] === "1"
      if ((m = out.match(/user=(\S+)/))) micamUserId = m[1]
      // Keep the service map fresh: relays exit on their own when a camera
      // sleeps, so a one-shot check would leave stale "active" entries that
      // block restarts. Auto-start missing relays only while the panel is
      // open; nothing pokes sleeping cameras unattended from here.
      if (micamAuthenticated && cameras.length > 0) checkMicamServices()
    }
  }

  function checkMicamServices() { micamServicesProc.running = true }
  Process {
    id: micamServicesProc
    command: ["systemctl", "--user", "list-units", "--type=service", "--state=running",
              "--no-legend", "--plain", "micam@*"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) return
      var text = String(stdout.text)
      var states = {}
      var lines = text.split("\n")
      for (var i = 0; i < lines.length; i++) {
        var m = lines[i].match(/micam@([0-9]+)\.service/)
        if (m) states[m[1]] = { active: true, port: portForDid(m[1]) }
      }
      micamServiceStates = states
      // Start any missing DIDs referenced by cameras — but only while the
      // panel is open, so a sleeping camera is not woken on every 30 s
      // status tick.
      if (micamAuthenticated && root.opened) {
        for (var c = 0; c < cameras.length; c++) {
          var cam = cameras[c]
          if (cam.did && !states[cam.did]) startMicamService(cam.did, cam.name)
        }
      }
    }
  }

  Process {
    id: micamStartProc
    property string currentDid: ""
    property string currentStreamName: ""
    command: ["systemctl", "--user", "start", "micam@" + currentDid]
    onExited: function(exitCode) {
      if (exitCode === 0) onMicamServiceStarted(currentDid, currentStreamName)
      else if (currentStreamName) setState(currentStreamName, "error",
        "Relay failed to start — check: systemctl --user status micam@" + currentDid)
    }
  }

  Process {
    id: checkMicamLiveProc
    property string currentDid: ""
    property string currentStreamName: ""
    property int currentAttempt: 0
    property bool retried: false
    command: ["curl", "-s", "--max-time", "2", "-r", "0-0",
              "http://127.0.0.1:" + portForDid(currentDid) + "/cam.ts"]
    onExited: function(code) {
      // 0 (finished) or 28 (timeout while reading body) both mean HTTP server is live
      if (code === 0 || code === 28) {
        var httpUrl = "http://127.0.0.1:" + portForDid(currentDid) + "/cam.ts"
        rewireStreamProc.currentStreamName = currentStreamName
        rewireStreamProc.currentUrl = httpUrl
        rewireStreamProc.currentDid = currentDid
        rewireStreamProc.running = true
        waitLiveTimer.stop()
      } else if (currentAttempt > 30 && !retried) {
        // Waking a sleeping Xiaomi camera plus the TUTK P2P handshake can
        // outlast a single patience window. Restart the relay once and keep
        // waiting; only then surface the error.
        console.log("surv: retrying relay for", currentDid)
        retried = true
        currentAttempt = 0
        startMicamService(currentDid, currentStreamName)
      } else if (currentAttempt > 60) {
        if (currentStreamName) setState(currentStreamName, "error",
          "Relay did not come up — the camera may be asleep. Try again in a minute.")
        waitLiveTimer.stop()
      } else {
        currentAttempt++
        waitLiveTimer.restart()
      }
    }
  }

  Process {
    id: rewireStreamProc
    property string currentStreamName: ""
    property string currentUrl: ""
    property string currentDid: ""
    command: {
      var u = go2rtcApiUrl + "/streams?name=" + encodeURIComponent(currentStreamName) + "&src=" + encodeURIComponent(currentUrl)
      return ["curl", "-s", "-m", "5", "-X", "PUT", u]
    }
    onExited: function(code) {
      if (code !== 0 || !currentStreamName) return
      fetchGo2rtcStreams()
      probeProc.currentStreamId = currentStreamName
      probeProc.currentDid = currentDid
      probeProc.currentName = currentStreamName
      probeProc.running = true
    }
  }

  // --- QR ---
  Process {
    id: qrFetchProc
    command: {
      var dc = String(Date.now())
      var u = "https://account.xiaomi.com/longPolling/loginUrl?_qrsize=480&qs=%3Fsid%3Dxiaomiio%26_json%3Dtrue&callback=https%3A%2F%2Fsts.api.io.mi.com%2Fsts&_hasLogo=false&sid=xiaomiio&serviceParam=&_locale=en_GB&_dc=" + dc
      return ["curl", "-s", "-m", "10", "--max-filesize", "65536", u]
    }
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) { qrWaiting = false; qrStatus = ""; micamError = "Cannot reach Xiaomi cloud."; return }
      try {
        var t = String(stdout.text)
        if (t.indexOf("&&&START&&&") === 0) t = t.substring(11)
        var d = JSON.parse(t)
        if (d.qr && d.lp) onQrUrlsReceived(d)
        else { qrWaiting = false; qrStatus = ""; micamError = "QR service returned no URL." }
      } catch (e) { qrWaiting = false; qrStatus = ""; micamError = "QR response invalid." }
    }
  }

  // Pre-flight for the QR image URL: follows the redirect chain (bounded)
  // without transferring the body, and the Image loader only gets the URL
  // when the chain ends with 200 on an allowlisted Xiaomi host.
  Process {
    id: qrProbeProc
    property string currentUrl: ""
    command: ["curl", "-s", "-L", "--max-redirs", "4", "-m", "10",
              "--max-filesize", "262144", "-o", "/dev/null",
              "-w", "%{url_effective} %{http_code}", currentUrl]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      if (!root.qrWaiting || root.qrImageUrl.length > 0) return
      var m = String(stdout.text).trim().match(/(\S+) (\d+)$/)
      if (code === 0 && m && parseInt(m[2], 10) === 200 && root.xiaomiUrlAllowed(m[1])) {
        root.qrImageUrl = currentUrl
      } else {
        root.qrWaiting = false; root.qrStatus = ""
        root.qrImageUrl = ""
        if (qrPollProc.running) qrPollProc.running = false
        root.micamError = "QR image redirect refused."
      }
    }
  }

  Process {
    id: qrPollProc
    command: ["curl", "-s", "-w", "\\nHTTP:%{http_code}", "-m", "15", "--max-filesize", "65536", qrPollUrl]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function() {
      var text = String(stdout.text)
      var code = 0, body = text
      var m = text.match(/HTTP:(\d+)\s*$/)
      if (m) { code = parseInt(m[1]); body = text.substring(0, m.index) }
      if (body.indexOf("&&&START&&&") === 0) body = body.substring(11)
      onQrPollResult(code, body)
    }
  }

  Process {
    id: qrLocationProc
    property string currentUserId: ""
    property string currentPassToken: ""
    property string currentSsecurity: ""
    property string currentLocation: ""
    // Dump the response headers to stdout (-D -) — both headers and the small
    // redirect body land on stdout, which the collector reads. No temp file,
    // no -o path, and the target is already restricted to Xiaomi origins.
    command: ["curl", "-s", "-D", "-", "-m", "10", "--max-filesize", "65536", currentLocation]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function() {
      var text = String(stdout.text)
      var serviceToken = ""
      var lines = text.split("\n")
      for (var i = 0; i < lines.length; i++) {
        // Only scan the header block (before the first blank line).
        if (lines[i].trim() === "") break
        var m = lines[i].match(/[Ss]ervice[Tt]oken=([^;\s\r]+)/)
        if (m) { serviceToken = m[1]; break }
      }
      onQrCredentialsReady(currentUserId, currentSsecurity, currentPassToken, serviceToken)
    }
  }

  // Write credentials from STDIN to keep them out of `ps`.
  // The stdinEnabled + write() pattern mirrors the clipboard plugin.
  Process {
    id: writeCredsProc
    property string payload: ""
    onStarted: {
      if (stdinEnabled) {
        write(payload + "\n")
        payload = ""
        stdinEnabled = false
      }
    }
    command: ["bash", "-c",
              "install -d -m 700 \"$HOME/.micam\" && " +
              "umask 077 && cat > \"$HOME/.micam/credentials.json\" && " +
              "chmod 600 \"$HOME/.micam/credentials.json\" && echo OK"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code) {
      onCredentialsWritten(code === 0 && String(stdout.text).indexOf("OK") !== -1)
    }
  }

  // (QR temp-file cleanup removed: the QR image now loads natively and headers
  // are parsed from stderr, so nothing is written to disk.)

  // === ALERT RUNTIME ===
  Timer {
    id: alertTimer
    interval: root.alertPollSec * 1000
    repeat: true
    running: root.alertsEnabled
    triggeredOnStart: true
    onTriggered: {
      root.alertTick()
      if (root.frigateUrl.length > 0 && !frigatePollProc.running)
        frigatePollProc.running = true
    }
  }

  // Motion differ: fetches all watched cameras' frames in one parallel curl
  // (width=320 forces go2rtc to re-encode, so byte size reflects image
  // content rather than H.264 keyframe boundaries, which swing 30-50% and
  // would false-trigger). Bodies go to /dev/null per URL; only the small
  // -w lines reach the collector, and %{urlnum} ties each line back to its
  // camera regardless of completion order. --max-filesize caps the network
  // read; -m caps total time.
  Process {
    id: alertBatchProc
    command: {
      var names = root.alertBatchNames
      if (names.length === 0) return ["true"]
      var cmd = ["curl", "-s", "-m", "15", "--max-filesize", "1048576", "-Z",
                 "-w", "SURVGEN:" + root.alertGen + " %{urlnum}:%{size_download}:%{http_code}\n"]
      for (var i = 0; i < names.length; i++) cmd.push("-o", "/dev/null")
      for (var j = 0; j < names.length; j++)
        cmd.push(go2rtcApiUrl + "/frame.jpeg?src=" + encodeURIComponent(names[j]) + "&width=320")
      return cmd
    }
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(code, killed) {
      // The watchdog already retired an abandoned batch (busy cleared, gen
      // bumped), so its late or killed exit must not touch the live run.
      if (!root.alertBusy) return
      var text = String(stdout.text)
      var g = text.match(/SURVGEN:(\d+) /)
      if (g && parseInt(g[1], 10) !== root.alertGen) return
      if (!killed && code === 0) processBatch(text)
      root.alertBusy = false
    }
  }

  Process {
    id: frigatePollProc
    // --max-filesize aborts curl while receiving if Content-Length exceeds
    // the cap (Frigate sets it on its JSON responses); the post-buffer length
    // check remains as a second guard. -m bounds duration.
    command: ["curl", "-s", "-m", "8", "--max-filesize", "262144",
              root.frigateUrl + "/api/events?limit=6&include_thumbnails=0"]
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) return
      var text = String(stdout.text)
      if (text.length === 0 || text.length > 262144) return
      var events
      try { events = JSON.parse(text) } catch (e) { return }
      if (!Array.isArray(events)) return
      var maxId = root.frigateMaxId
      for (var i = 0; i < events.length; i++) {
        var ev = events[i]
        if (!ev || typeof ev.id !== "string") continue
        var num = parseInt(ev.id, 10)
        if (isNaN(num) || num <= root.frigateMaxId) continue
        if (num > maxId) maxId = num
        var label = String(ev.label || "motion")
        var kind = (label === "person") ? "person"
            : (label === "sound") ? "sound" : "motion"
        // Only trust cameras the user actually opted in to watch.
        var cam = root.safeCamName(ev.camera)
        var known = cameras.some(function(c) {
          return c.alerts === true && String(c.name) === cam
        })
        if (known) root.triggerEvent(cam, kind)
      }
      root.frigateMaxId = maxId
    }
  }

  // External triggers: any process can fire a named event with one line,
  //   echo "person Front balcony" | socat - UNIX-CONNECT:<this socket>
  // (cameras without local RTSP, Home Assistant shell_commands, scripts).
  // The protocol is "<motion|person|sound> <camera name>\n". Events only
  // fire for configured cameras with per-camera alerts on, so a local
  // process cannot fabricate notifications for arbitrary names.
  readonly property string eventSocketPath: (Quickshell.env("XDG_RUNTIME_DIR")
      || (Quickshell.env("HOME") + "/.cache")) + "/omarchy-surv-events.sock"

  SocketServer {
    active: root.alertsEnabled
    path: root.eventSocketPath

    handler: Socket {
      id: eventSocket

      parser: SplitParser {
        splitMarker: "\n"
        onRead: function(data) {
          var line = String(data).trim()
          if (line.length === 0) return
          var sp = line.indexOf(" ")
          var kind = (sp === -1 ? line : line.substring(0, sp)).toLowerCase()
          var cam = root.safeCamName(sp === -1 ? "" : line.substring(sp + 1))
          if (kind !== "motion" && kind !== "person" && kind !== "sound") {
            eventSocket.write("bad kind\n")
            eventSocket.flush()
            eventSocket.connected = false
            return
          }
          // Same allowlist as the Frigate path: only opted-in cameras count.
          var known = root.cameras.some(function(c) {
            return c.alerts === true && String(c.name) === cam
          })
          if (!known) {
            eventSocket.write("unknown camera\n")
            eventSocket.flush()
            eventSocket.connected = false
            return
          }
          root.triggerEvent(cam, kind)
          eventSocket.write("ok\n")
          eventSocket.flush()
          eventSocket.connected = false
        }
      }
    }
  }

  // Zero-arg conveniences (this Quickshell's IpcHandler reflects only
  // argument-less functions): omarchy-shell gosumarchy.surv testPerson
  IpcHandler {
    target: "gosumarchy.surv"

    function testMotion(): string { root.triggerEvent("Test", "motion"); return "ok" }
    function testPerson(): string { root.triggerEvent("Test", "person"); return "ok" }
  }

  // === UI ===
  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰄀"
    active: cameras.length === 0
    activeColor: root.urgent
    dimmed: cameras.length === 0
    tooltipText: cameras.length === 0
        ? strings.t("tooltip.noCameras")
        : strings.tn("panel.count", cameras.length).arg(Commons.I18n.formatNumber(cameras.length))
    onPressed: function(code) {
      if (code === Qt.MiddleButton) root.refreshSnapshots()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(440))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(720))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: {
        if (root.qrWaiting) root.cancelQrLogin()
        root.close()
      }
      onTextKey: function(key) {
        if (key === "a") root.startAddCamera()
        else if (key === "r") root.refreshSnapshots()
        else if (key === "d") root.discoverCameras()
        else if (key === "s") root.settingsOpen = !root.settingsOpen
        else if (key === "Escape") {
          if (root.settingsOpen) root.settingsOpen = false
          root.editing = null; root.confirmingDelete = -1
        }
      }
      onMoveRequested: function(dx, dy) {
        if (dy === 0) return
        var bottom = Math.max(0, scroller.contentHeight - scroller.height)
        scroller.contentY = Math.max(0, Math.min(bottom, scroller.contentY + dy * Style.space(48)))
      }

      Flickable {
        id: scroller
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          width: scroller.width
          spacing: Style.space(12)

          // Header
          Row {
            width: parent.width
            spacing: Style.space(10)
            Item {
              width: Style.space(44); height: Style.space(44)
              anchors.verticalCenter: parent.verticalCenter
              Image {
                anchors.fill: parent; anchors.margins: Style.space(4)
                sourceSize.width: 96; sourceSize.height: 96
                fillMode: Image.PreserveAspectFit
                source: Qt.resolvedUrl("omarchy-cameras.svg")
              }
            }
            Column {
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)
              width: parent.width - Style.space(44) - Style.space(10) - (Style.space(32) + Style.space(10)) * 2
              Text {
                textFormat: Text.PlainText; text: strings.t("panel.title")
                color: root.foreground; font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle; font.bold: true
              }
              Text {
                textFormat: Text.PlainText
                text: strings.tn("panel.count", cameras.length).arg(Commons.I18n.formatNumber(cameras.length)) + " • " +
                      (root.micamAuthenticated ? strings.t("panel.relayOn") : strings.t("panel.relayOff")) + " • " +
                      (root.go2rtcRunning ? strings.t("panel.go2rtcOn") : strings.t("panel.go2rtcOff"))
                color: root.dim; font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
            IconAction {
              anchors.verticalCenter: parent.verticalCenter
              glyph: "󰒓"
              tooltip: strings.t("panel.settings")
              iconColor: root.settingsOpen ? root.accent : root.dim
              accentColor: root.accent
              onTriggered: {
                root.settingsOpen = !root.settingsOpen
                if (root.settingsOpen) root.editing = null
              }
            }
            IconAction {
              anchors.verticalCenter: parent.verticalCenter
              glyph: "󰅖"
              tooltip: strings.t("panel.quit")
              iconColor: root.dim
              onTriggered: root.close()
            }
          }

          // Error banner
          Banner {
            visible: root.go2rtcError !== "" || root.micamError !== ""
            width: parent.width
            text: root.go2rtcError !== "" ? root.go2rtcError : root.micamError
            tint: root.urgent
            onClose: { root.go2rtcError = ""; root.micamError = "" }
          }

          // QR sign-in card
          Rectangle {
            visible: !root.micamAuthenticated && root.micamInstalled && root.micamJavaReady && !root.editing && !root.settingsOpen
            width: parent.width
            height: qrCardCol.implicitHeight + Style.space(24)
            radius: Style.cornerRadius
            color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.08)
            border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.4)
            border.width: 1

            Column {
              id: qrCardCol
              anchors.fill: parent; anchors.margins: Style.space(12)
              spacing: Style.space(10)

              Text {
                textFormat: Text.PlainText; text: "󰌑  " + strings.t("banner.qr")
                color: root.accent; font.family: root.fontFamily
                font.pixelSize: Style.font.body; font.bold: true
              }
              Text {
                textFormat: Text.PlainText
                text: strings.t("banner.qrHint")
                color: root.dim; font.family: root.fontFamily
                font.pixelSize: Style.font.caption; wrapMode: Text.WordWrap
                width: qrCardCol.width
              }
              Rectangle {
                visible: root.qrWaiting
                width: Math.min(qrCardCol.width, Style.space(220))
                height: width
                anchors.horizontalCenter: parent.horizontalCenter
                radius: Style.cornerRadius
                color: "white"
                Image {
                  anchors.fill: parent; anchors.margins: Style.space(8)
                  fillMode: Image.PreserveAspectFit
                  source: root.qrWaiting && root.qrImageUrl.length > 0 ? root.qrImageUrl : ""
                  cache: false
                  asynchronous: true
                  onStatusChanged: if (status === Image.Error) root.onQrImageFailed()
                }
              }
              Row {
                visible: root.qrWaiting
                anchors.horizontalCenter: parent.horizontalCenter
                spacing: Style.space(8)
                Text { textFormat: Text.PlainText; text: root.qrStatus; color: root.accent;
                  font.family: root.fontFamily; font.pixelSize: Style.font.bodySmall }
              }
              Button {
                width: parent.width
                visible: !root.qrWaiting
                text: strings.t("banner.qrButton"); iconText: "󰒍"
                bordered: true; foreground: root.foreground
                onClicked: root.startQrLogin()
              }
              Button {
                width: parent.width
                visible: root.qrWaiting
                text: strings.t("banner.cancel"); iconText: "󰜽"; foreground: root.urgent
                onClicked: root.cancelQrLogin()
              }
            }
          }

          // Missing prerequisite
          Banner {
            visible: !root.micamInstalled || !root.micamJavaReady
            width: parent.width
            text: !root.micamInstalled
              ? "micam not built. Run: cd ~/.local/share/micam-src/micam && mise exec -- mvn package"
              : "Java missing. Run: mise use -g java"
            tint: root.warn
          }

          // Discovery status
          Rectangle {
            visible: root.discovering
            width: parent.width
            height: Style.space(36)
            radius: Style.cornerRadius
            color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.12)
            border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.4)
            border.width: 1
            Row {
              anchors.fill: parent; anchors.margins: Style.space(10)
              spacing: Style.space(10)
              Text {
                textFormat: Text.PlainText; text: "󰑓"
                color: root.accent; font.family: root.fontFamily
                RotationAnimation on rotation { loops: Animation.Infinite; duration: 1500; from: 0; to: 360 }
              }
              Text { textFormat: Text.PlainText; text: root.discoverStatus; color: root.accent;
                font.family: root.fontFamily; font.pixelSize: Style.font.bodySmall }
            }
          }

          // Add/Edit form
          Rectangle {
            visible: root.editing !== null
            width: parent.width
            height: editFormCol.implicitHeight + Style.space(18)
            radius: Style.cornerRadius
            color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.04)
            border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.45)
            border.width: 1

            Column {
              id: editFormCol
              anchors.fill: parent; anchors.margins: Style.space(9)
              spacing: Style.space(8)

              // Title + close, one compact row
              Item {
                width: parent.width
                height: Math.max(formTitle.implicitHeight, closeBtn.height)
                Text {
                  id: formTitle
                  anchors.left: parent.left
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText
                  text: root.editing && root.editing.mode === "edit" ? strings.t("form.titleEdit") : strings.t("form.titleAdd")
                  color: root.foreground; font.family: root.fontFamily
                  font.pixelSize: Style.font.body; font.bold: true
                }
                IconAction {
                  id: closeBtn
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  glyph: "󰅖"; tooltip: strings.t("tooltip.cancel")
                  iconColor: root.dim
                  onTriggered: root.cancelEdit()
                }
              }

              // Provider switch (add mode only; editing keeps its provider)
              Segmented {
                visible: root.editing && root.editing.mode === "add"
                anchors.horizontalCenter: parent.horizontalCenter
                index: ["cloud", "rtsp", "source"].indexOf(
                    root.editing ? root.editing.provider : "cloud")
                items: [strings.t("form.providerCloud"),
                        strings.t("form.providerRtsp"),
                        strings.t("form.providerSource")]
                onActivated: function(i) {
                  if (root.editing) {
                    root.editing.provider = ["cloud", "rtsp", "source"][i]
                    root.editing.useCloud = (i === 0)
                    root.editing = root.editing
                  }
                }
              }

              FormField {
                label: strings.t("form.name")
                placeholder: strings.t("form.namePlaceholder")
                text: root.editing ? root.editing.name : ""
                onEdited: function(t) { if (root.editing) { root.editing.name = t; root.editing = root.editing } }
              }

              // Cloud: DID + Model side by side to keep the card short
              Row {
                visible: root.editing && root.editing.provider === "cloud"
                width: parent.width
                spacing: Style.space(8)
                FormField {
                  fixedWidth: (parent.width - Style.space(8)) / 2
                  label: strings.t("form.did")
                  placeholder: "1107253535"
                  text: root.editing ? root.editing.did : ""
                  onEdited: function(t) { if (root.editing) { root.editing.did = t; root.editing = root.editing } }
                }
                FormField {
                  fixedWidth: (parent.width - Style.space(8)) / 2
                  label: strings.t("form.model")
                  placeholder: "mxiang.camera.c301"
                  text: root.editing ? root.editing.model : ""
                  onEdited: function(t) { if (root.editing) { root.editing.model = t; root.editing = root.editing } }
                }
              }

              FormField {
                visible: root.editing && root.editing.provider === "rtsp"
                label: strings.t("form.rtspUrl")
                placeholder: "rtsp://host:554/stream"
                text: root.editing ? root.editing.url : ""
                onEdited: function(t) { if (root.editing) { root.editing.url = t; root.editing = root.editing } }
              }

              // Any go2rtc-native source: QR-paired vendor clouds included.
              // Vendor chips prefill the right scheme template; the field
              // stays freely editable either way.
              Flow {
                id: vendorFlow
                visible: root.editing && root.editing.provider === "source"
                width: parent.width
                spacing: Style.space(4)

                Repeater {
                  model: Object.keys(root.vendorTemplates)
                  delegate: Rectangle {
                    id: chip
                    required property var modelData
                    property bool chosen: root.editing && root.editing.sourceVendor === chip.modelData
                    width: chipLabel.implicitWidth + Style.space(14)
                    height: chipLabel.implicitHeight + Style.space(6)
                    radius: height / 2
                    color: chip.chosen
                      ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.22) : "transparent"
                    border.color: chip.chosen ? root.accent
                      : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.18)
                    border.width: 1
                    Text {
                      id: chipLabel
                      anchors.centerIn: parent
                      textFormat: Text.PlainText; text: chip.modelData
                      color: chip.chosen ? root.accent : root.dim
                      font.family: root.fontFamily; font.pixelSize: Style.font.bodySmall
                      font.bold: chip.chosen
                    }
                    MouseArea {
                      anchors.fill: parent
                      cursorShape: Qt.PointingHandCursor
                      onClicked: {
                        if (!root.editing) return
                        root.editing.sourceVendor = chip.modelData
                        root.editing.source = root.vendorTemplates[chip.modelData]
                        root.editing = root.editing
                      }
                    }
                  }
                }
              }

              Text {
                visible: root.editing && root.editing.provider === "source"
                width: parent.width
                textFormat: Text.PlainText
                text: root.editing && root.editing.sourceVendor.length > 0
                    ? strings.t("form.sourceVendorHint") + "  go2rtc/internal/" + root.editing.sourceVendor.toLowerCase()
                    : strings.t("form.sourceHint")
                color: Qt.alpha(root.dim, 0.85)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption; wrapMode: Text.WordWrap
              }

              FormField {
                visible: root.editing && root.editing.provider === "source"
                label: strings.t("form.source")
                placeholder: "tuya:Living room"
                text: root.editing ? root.editing.source : ""
                onEdited: function(t) { if (root.editing) { root.editing.source = t; root.editing = root.editing } }
              }

              // Snapshot stays optional: go2rtc can frame-grab by name anyway.
              FormField {
                visible: root.editing && root.editing.provider !== "cloud"
                label: strings.t("form.snapshot")
                placeholder: "http://host/snapshot.jpg"
                text: root.editing ? root.editing.thumbnailUrl : ""
                onEdited: function(t) { if (root.editing) { root.editing.thumbnailUrl = t; root.editing = root.editing } }
              }

              Button {
                visible: root.editing !== null
                width: parent.width
                iconText: root.editing && root.editing.alerts ? "󰂚" : "󰂛"
                text: root.editing && root.editing.alerts ? strings.t("form.alertsOn") : strings.t("form.alertsOff")
                foreground: root.editing && root.editing.alerts ? root.accent : root.dim
                onClicked: {
                  if (root.editing) {
                    root.editing.alerts = !(root.editing.alerts === true)
                    root.editing = root.editing
                  }
                }
              }

              Row {
                width: parent.width
                spacing: Style.space(8)
                Button {
                  width: (parent.width - Style.space(8)) / 2
                  text: strings.t("banner.cancel"); iconText: "󰜽"; foreground: root.dim
                  onClicked: root.cancelEdit()
                }
                Button {
                  width: (parent.width - Style.space(8)) / 2
                  text: root.editing && root.editing.mode === "edit" ? strings.t("form.save") : strings.t("form.add")
                  iconText: "󰄬"; bordered: true; foreground: root.foreground
                  enabled: root.editingValid()
                  onClicked: root.commitEdit()
                }
              }
            }
          }

          // Delete confirmation
          Banner {
            visible: root.confirmingDelete >= 0
            width: parent.width
            text: strings.t("banner.delete").arg(cameras[confirmingDelete] ? cameras[confirmingDelete].name : strings.t("banner.thisCamera"))
            tint: root.urgent
            actions: [
              { label: strings.t("banner.cancel"), onClicked: root.cancelDelete() },
              { label: strings.t("action.delete"), primary: true, onClicked: root.confirmDelete() }
            ]
          }

          PanelSeparator { width: parent.width; foreground: root.foreground; visible: !root.editing && !root.showDiscoveryPicker && !root.settingsOpen }

          // Cameras section header + Add button
          Item {
            width: parent.width
            height: Math.max(sectionLabel.implicitHeight, addBtn.implicitHeight)
            visible: !root.editing && !root.showDiscoveryPicker && !root.settingsOpen
            Text {
              id: sectionLabel
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              textFormat: Text.PlainText; text: strings.t("panel.cameras")
              color: root.dim; font.family: root.fontFamily
              font.pixelSize: Style.font.caption; font.bold: true; font.letterSpacing: 1.2
            }
            Button {
              id: addBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              iconText: "󰐕"; text: strings.t("panel.add")
              foreground: root.accent
              onClicked: root.startAddCamera()
            }
          }

          // Camera rows
          Column {
            width: parent.width
            spacing: Style.space(8)
            visible: cameras.length > 0 && !root.editing && root.confirmingDelete < 0 && !root.showDiscoveryPicker && !root.settingsOpen
            Repeater {
              model: cameras
              delegate: CameraRow {
                required property var modelData
                required property int index
                width: parent.width
                cameraName: modelData.name
                cameraModel: modelData.model || ""
                cameraDid: modelData.did || ""
                hasUrl: !!(modelData.url)
                snapshotUrl: modelData.thumbnailUrl || ""
                state: root.stateOf(root.streamIdOf(index))
                stateDetail: root.detailOf(root.streamIdOf(index))
                relayActive: modelData.did ? root.serviceActiveFor(modelData.did) : false
                alertOn: modelData.alerts === true
                onToggleAlerts: root.toggleCameraAlerts(index)
                isFirst: index === 0
                isLast: index === cameras.length - 1
                onPlay: root.openCamera(index)
                onEdit: root.startEditCamera(index)
                onDeleteCamera: root.requestDelete(index)
                onMoveUp: root.moveCamera(index, -1)
                onMoveDown: root.moveCamera(index, 1)
              }
            }
          }

          // Empty state
          Text {
            visible: cameras.length === 0 && !root.editing && !root.showDiscoveryPicker && !root.settingsOpen
            width: parent.width
            textFormat: Text.PlainText
            text: root.go2rtcRunning
              ? strings.t("panel.empty")
              : strings.t("panel.go2rtcMissing")
            color: root.dim; font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall; wrapMode: Text.WordWrap
            horizontalAlignment: Text.AlignHCenter
          }

          // Discovery picker
          Rectangle {
            visible: root.showDiscoveryPicker && !root.editing
            width: parent.width
            height: Math.min(discoveredDevices.length, 8) * Style.space(46) + Style.space(100)
            radius: Style.cornerRadius
            color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.05)
            border.color: root.accent
            border.width: 1
            Column {
              anchors.fill: parent; anchors.margins: Style.space(10)
              spacing: Style.space(6)
              Text {
                textFormat: Text.PlainText
                text: strings.tn("discovery.count", discoveredDevices.length).arg(Commons.I18n.formatNumber(discoveredDevices.length))
                color: root.accent; font.family: root.fontFamily
                font.pixelSize: Style.font.body; font.bold: true
              }
              Repeater {
                model: discoveredDevices
                delegate: Item {
                  required property var modelData
                  width: parent.width
                  height: Style.space(40)

                  readonly property string did: root.extractDid(modelData.url)
                  readonly property bool added: root.cameraAlreadyHasDid(did)

                  Row {
                    anchors.fill: parent
                    spacing: Style.space(8)
                    Rectangle {
                      width: Style.space(28); height: Style.space(28)
                      radius: Style.cornerRadius
                      anchors.verticalCenter: parent.verticalCenter
                      color: added ? Qt.rgba(root.dim.r, root.dim.g, root.dim.b, 0.15)
                                  : Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.2)
                      Text {
                        anchors.centerIn: parent
                        textFormat: Text.PlainText
                        text: added ? "✓" : "󰄀"
                        color: added ? root.dim : root.accent
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.bodySmall
                      }
                    }
                    Column {
                      anchors.verticalCenter: parent.verticalCenter
                      width: parent.width - Style.space(28) - addOneBtn.implicitWidth - parent.spacing * 2
                      spacing: 0
                      Text {
                        textFormat: Text.PlainText; text: modelData.name
                        color: added ? root.dim : root.foreground
                        font.family: root.fontFamily; font.pixelSize: Style.font.body
                        elide: Text.ElideRight; width: parent.width
                      }
                      Text {
                        textFormat: Text.PlainText; text: modelData.info || ""
                        color: root.dim; font.family: root.fontFamily
                        font.pixelSize: Style.font.caption
                        elide: Text.ElideRight; width: parent.width
                      }
                    }
                    Button {
                      id: addOneBtn
                      anchors.verticalCenter: parent.verticalCenter
                      text: added ? strings.t("discovery.added") : strings.t("panel.add")
                      enabled: !added
                      foreground: added ? root.dim : root.accent
                      onClicked: root.pickDiscoveredDevice(modelData)
                    }
                  }
                }
              }
              Row {
                width: parent.width
                spacing: Style.space(8)
                Button {
                  width: (parent.width - Style.space(8)) / 2
                  text: strings.t("discovery.addAll"); iconText: "󰐕"; bordered: true; foreground: root.accent
                  enabled: discoveredDevices.some(function(d) { return !root.cameraAlreadyHasDid(root.extractDid(d.url)) })
                  onClicked: root.addAllNewDiscovered()
                }
                Button {
                  width: (parent.width - Style.space(8)) / 2
                  text: strings.t("action.done"); foreground: root.dim
                  onClicked: { root.showDiscoveryPicker = false; discoveredDevices = [] }
                }
              }
            }
          }

          // Settings view (Alerts & Sounds). All edits persist debounced to
          // the bar layout entry; numeric inputs clamp on entry.
          Rectangle {
            visible: root.settingsOpen
            width: parent.width
            height: settingsCol.implicitHeight + Style.space(20)
            radius: Style.cornerRadius
            color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.04)
            border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.45)
            border.width: 1

            Column {
              id: settingsCol
              anchors.fill: parent; anchors.margins: Style.space(10)
              spacing: Style.space(8)

              Item {
                width: parent.width
                height: Math.max(settingsTitle.implicitHeight, settingsClose.height)
                Text {
                  id: settingsTitle
                  anchors.left: parent.left
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText; text: strings.t("settings.title")
                  color: root.foreground; font.family: root.fontFamily
                  font.pixelSize: Style.font.body; font.bold: true
                }
                IconAction {
                  id: settingsClose
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  glyph: "󰅖"; tooltip: strings.t("panel.quit")
                  iconColor: root.dim
                  onTriggered: { root.settingsOpen = false; root.persist() }
                }
              }

              Button {
                width: parent.width
                iconText: root.alertsEnabled ? "󰂚" : "󰂛"
                text: root.alertsEnabled ? strings.t("panel.alertsOn") : strings.t("panel.alertsOff")
                foreground: root.alertsEnabled ? root.accent : root.dim
                bordered: root.alertsEnabled
                onClicked: { root.alertsEnabled = !root.alertsEnabled; root.persist() }
              }

              Row {
                width: parent.width
                spacing: Style.space(6)
                FormField {
                  fixedWidth: parent.width - Style.space(38)
                  label: strings.t("settings.soundMotion")
                  placeholder: "/usr/share/sounds/freedesktop/stereo/bell.oga"
                  text: root.soundMotion
                  onEdited: function(t) { root.soundMotion = t.trim(); root.settingEdited() }
                }
                IconAction {
                  anchors.bottom: parent.bottom
                  glyph: "󰕾"; tooltip: strings.t("settings.preview")
                  iconColor: root.dim; accentColor: root.accent
                  shown: root.soundMotion.length > 0
                  onTriggered: if (root.soundMotion.length > 0)
                    Quickshell.execDetached(["pw-play", root.soundMotion])
                }
              }

              Row {
                width: parent.width
                spacing: Style.space(6)
                FormField {
                  fixedWidth: parent.width - Style.space(38)
                  label: strings.t("settings.soundPerson")
                  placeholder: "/usr/share/sounds/freedesktop/stereo/dialog-warning.oga"
                  text: root.soundPerson
                  onEdited: function(t) { root.soundPerson = t.trim(); root.settingEdited() }
                }
                IconAction {
                  anchors.bottom: parent.bottom
                  glyph: "󰕾"; tooltip: strings.t("settings.preview")
                  iconColor: root.dim; accentColor: root.accent
                  shown: root.soundPerson.length > 0
                  onTriggered: if (root.soundPerson.length > 0)
                    Quickshell.execDetached(["pw-play", root.soundPerson])
                }
              }

              Row {
                width: parent.width
                spacing: Style.space(8)
                FormField {
                  fixedWidth: (parent.width - Style.space(8)) / 2
                  label: strings.t("settings.poll")
                  text: String(root.alertPollSec)
                  onEdited: function(t) {
                    var n = parseInt(t, 10)
                    if (!isNaN(n)) { root.alertPollSec = Math.max(5, Math.min(60, n)); root.settingEdited() }
                  }
                }
                FormField {
                  fixedWidth: (parent.width - Style.space(8)) / 2
                  label: strings.t("settings.cooldown")
                  text: String(root.alertCooldownSec)
                  onEdited: function(t) {
                    var n = parseInt(t, 10)
                    if (!isNaN(n)) { root.alertCooldownSec = Math.max(5, Math.min(900, n)); root.settingEdited() }
                  }
                }
              }

              // Sensitivity: vendor-style presets instead of a raw percent.
              Item {
                width: parent.width
                height: Math.max(sensLabel.implicitHeight, sensPicker.height)
                Text {
                  id: sensLabel
                  anchors.left: parent.left
                  anchors.verticalCenter: parent.verticalCenter
                  textFormat: Text.PlainText; text: strings.t("settings.sensitivity")
                  color: root.dim; font.family: root.fontFamily
                  font.pixelSize: Style.font.caption; font.bold: true
                }
                Segmented {
                  id: sensPicker
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  index: ["low", "medium", "high"].indexOf(root.alertSensitivity)
                  items: [strings.t("settings.sensLow"),
                          strings.t("settings.sensMedium"),
                          strings.t("settings.sensHigh")]
                  onActivated: function(i) {
                    root.alertSensitivity = ["low", "medium", "high"][i]
                    root.settingEdited()
                  }
                }
              }

              FormField {
                label: strings.t("settings.frigate")
                placeholder: "http://192.168.1.20:5000"
                text: root.frigateUrl
                onEdited: function(t) {
                  root.frigateUrl = root.validFrigateUrl(t)
                  root.frigateMaxId = 0
                  root.settingEdited()
                }
              }

              Button {
                width: parent.width
                iconText: root.alertLive ? "󰈄" : "󰒢"
                text: root.alertLive ? strings.t("settings.liveOn") : strings.t("settings.liveOff")
                foreground: root.alertLive ? root.accent : root.dim
                bordered: root.alertLive
                onClicked: { root.alertLive = !root.alertLive; root.persist() }
              }

              Button {
                width: parent.width
                iconText: root.alertsNotify ? "󰂜" : "󰂠"
                text: root.alertsNotify ? strings.t("settings.notifyOn") : strings.t("settings.notifyOff")
                foreground: root.alertsNotify ? root.foreground : root.dim
                onClicked: { root.alertsNotify = !root.alertsNotify; root.persist() }
              }

              // Diagnostics line: proves the differ is sampling and shows how
              // much change each camera last saw (kept English per Omarchy
              // convention for diagnostic output).
              Text {
                width: parent.width
                textFormat: Text.PlainText
                text: strings.t("settings.diagnostics") + ": " + root.diagText
                color: Qt.alpha(root.dim, 0.85)
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption; wrapMode: Text.WordWrap
                Component.onCompleted: root.updateDiag()
              }
            }
          }

          PanelSeparator { width: parent.width; foreground: root.foreground; visible: !root.editing && !root.settingsOpen }

          // Actions
          Column {
            width: parent.width
            spacing: Style.space(8)
            visible: !root.editing && !root.showDiscoveryPicker && !root.settingsOpen

            Button {
              width: parent.width
              iconText: "󰍉"
              text: discovering ? strings.t("banner.discover") : strings.t("banner.discoverBtn")
              enabled: go2rtcRunning && !discovering
              bordered: true; foreground: root.foreground
              onClicked: root.discoverCameras()
            }
            Row {
              width: parent.width
              spacing: Style.space(8)
              Button {
                width: (parent.width - Style.space(16)) / 3
                iconText: "󰑓"; text: strings.t("panel.refresh"); foreground: root.foreground
                enabled: !discovering
                onClicked: root.refreshSnapshots()
              }
              Button {
                width: (parent.width - Style.space(16)) / 3
                iconText: "󰈹"; text: strings.t("panel.go2rtcUI")
                enabled: go2rtcRunning; foreground: root.foreground
                onClicked: root.openGo2rtcWebUi()
              }
              Button {
                width: (parent.width - Style.space(16)) / 3
                iconText: go2rtcRunning ? "󰓇" : "󰐊"
                text: go2rtcRunning ? strings.t("panel.go2rtcRunning") : strings.t("panel.go2rtcStart")
                enabled: !go2rtcRunning; foreground: root.foreground
                onClicked: root.startGo2rtc()
              }
            }
            Row {
              width: parent.width
              spacing: Style.space(8)
              Button {
                width: parent.width
                iconText: root.alertsEnabled ? "󰂚" : "󰂛"
                text: root.alertsEnabled ? strings.t("panel.alertsOn") : strings.t("panel.alertsOff")
                foreground: root.alertsEnabled ? root.accent : root.dim
                bordered: root.alertsEnabled
                onClicked: {
                  root.alertsEnabled = !root.alertsEnabled
                  root.persist()
                }
              }
            }
          }
        }
      }
    }
  }

  // Inline banner
  component Banner: Rectangle {
    id: banner
    property string text: ""
    property color tint: root.urgent
    property var actions: []
    signal close()
    implicitHeight: Math.max(bannerRow.implicitHeight, bannerCol.implicitHeight) + Style.space(20)
    radius: Style.cornerRadius
    color: Qt.rgba(banner.tint.r, banner.tint.g, banner.tint.b, 0.1)
    border.color: Qt.rgba(banner.tint.r, banner.tint.g, banner.tint.b, 0.4)
    border.width: 1

    Row {
      id: bannerRow
      anchors.fill: parent
      anchors.margins: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText; text: "!"
        color: banner.tint; font.family: root.fontFamily; font.bold: true
        font.pixelSize: Style.font.body
        anchors.verticalCenter: parent.verticalCenter
      }
      Column {
        id: bannerCol
        width: bannerRow.width - Style.space(20) - actionsRow.width - (banner.actions.length ? Style.space(8) : 0)
        spacing: Style.space(6)
        anchors.verticalCenter: parent.verticalCenter
        Text {
          textFormat: Text.PlainText; text: banner.text
          color: banner.tint; font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall; wrapMode: Text.WordWrap
          width: bannerCol.width
        }
      }
      Row {
        id: actionsRow
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(6)
        visible: banner.actions.length > 0
        Repeater {
          model: banner.actions
          delegate: Button {
            required property var modelData
            text: modelData.label
            foreground: modelData.primary ? banner.tint : root.dim
            onClicked: modelData.onClicked()
          }
        }
        Button {
          visible: banner.actions.length === 0
          iconText: "󰅚"
          foreground: banner.tint
          onClicked: banner.close()
        }
      }
    }
  }

  // Form field
  component FormField: Column {
    id: field
    property string label: ""
    property string placeholder: ""
    property string text: ""
    property real fixedWidth: -1
    signal edited(string value)
    width: field.fixedWidth > 0 ? field.fixedWidth : (parent ? parent.width : 200)
    spacing: Style.space(3)
    Text {
      visible: field.label.length > 0
      textFormat: Text.PlainText; text: field.label
      color: root.dim; font.family: root.fontFamily
      font.pixelSize: Style.font.caption; font.bold: true
    }
    Rectangle {
      width: field.width
      height: input.implicitHeight + Style.space(14)
      radius: Style.cornerRadius
      color: input.activeFocus
        ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.08)
        : Qt.rgba(0, 0, 0, 0.2)
      border.color: input.activeFocus ? root.accent
        : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)
      border.width: 1
      Behavior on border.color { ColorAnimation { duration: Style.duration(120) } }
      Behavior on color { ColorAnimation { duration: Style.duration(120) } }
      TextField {
        id: input
        anchors.fill: parent
        anchors.leftMargin: Style.space(10); anchors.rightMargin: Style.space(10)
        verticalAlignment: TextInput.AlignVCenter
        placeholderText: field.placeholder
        placeholderTextColor: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.35)
        text: field.text
        color: root.foreground
        background: null
        font.family: root.fontFamily; font.pixelSize: Style.font.body
        onTextChanged: if (text !== field.text) field.edited(text)
      }
    }
  }

  // Segmented pill selector (source switcher in the add form)
  component Segmented: Rectangle {
    id: seg
    property int index: 0
    property var items: []
    readonly property color onAccent: root.accent.hslLightness > 0.55
      ? Qt.darker(root.accent, 3.2) : Qt.lighter(root.accent, 6)
    signal activated(int index)
    width: segRow.width + Style.space(6)
    height: Style.space(30)
    radius: height / 2
    color: Qt.rgba(0, 0, 0, 0.22)
    border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.12)
    border.width: 1
    Row {
      id: segRow
      anchors.verticalCenter: parent.verticalCenter
      x: Style.space(3)
      spacing: 0
      Repeater {
        model: seg.items
        delegate: Rectangle {
          id: item
          required property var modelData
          required property int index
          width: itemLabel.implicitWidth + Style.space(22)
          height: seg.height - Style.space(6)
          radius: height / 2
          color: item.index === seg.index
            ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.9) : "transparent"
          Behavior on color { ColorAnimation { duration: Style.duration(140) } }
          Text {
            id: itemLabel
            anchors.centerIn: parent
            textFormat: Text.PlainText; text: item.modelData
            color: item.index === seg.index ? seg.onAccent : root.dim
            font.family: root.fontFamily; font.pixelSize: Style.font.bodySmall
            font.bold: item.index === seg.index
          }
          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: seg.activated(item.index)
          }
        }
      }
    }
  }

  // Camera row
  component CameraRow: Rectangle {
    id: row
    property string cameraName: ""
    property string cameraModel: ""
    property string cameraDid: ""
    property bool hasUrl: false
    property string snapshotUrl: ""
    property string state: "unknown"
    property string stateDetail: ""
    property bool relayActive: false
    property bool alertOn: false
    property bool isFirst: false
    property bool isLast: false
    signal play()
    signal edit()
    signal deleteCamera()
    signal moveUp()
    signal moveDown()
    signal toggleAlerts()

    readonly property color stateColor: {
      if (state === "online") return root.ok
      if (state === "error") return root.urgent
      if (state === "probing") return root.accent
      return root.dim
    }

    height: Style.space(72)
    radius: Style.cornerRadius
    color: hoverArea.containsMouse
      ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.08)
      : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.04)
    border.color: state === "error"
      ? Qt.rgba(root.urgent.r, root.urgent.g, root.urgent.b, 0.4)
      : (hoverArea.containsMouse
        ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.4)
        : Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.08))
    border.width: 1

    Behavior on color { ColorAnimation { duration: Style.duration(120) } }
    Behavior on border.color { ColorAnimation { duration: Style.duration(120) } }

    Row {
      anchors.fill: parent
      anchors.leftMargin: Style.space(10); anchors.rightMargin: Style.space(8)
      spacing: Style.space(10)

      Rectangle {
        id: thumb
        anchors.verticalCenter: parent.verticalCenter
        width: Style.space(56); height: Style.space(42)
        radius: Style.cornerRadius
        color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.06)
        clip: true
        Image {
          anchors.fill: parent
          fillMode: Image.PreserveAspectCrop
          source: row.snapshotUrl
          sourceSize.width: width * 2; sourceSize.height: height * 2
          cache: false; asynchronous: true
          visible: status === Image.Ready
        }
        Text {
          anchors.centerIn: parent
          visible: !(thumb.children.length > 0 && thumb.children[0].status === Image.Ready)
          textFormat: Text.PlainText; text: "󰄀"
          color: root.dim; font.family: root.fontFamily; font.pixelSize: Style.font.body
        }
        Rectangle {
          anchors.bottom: parent.bottom; anchors.right: parent.right
          anchors.margins: 3
          width: Style.space(8); height: width; radius: width / 2
          visible: row.state !== "unknown"
          color: row.stateColor
          border.color: Qt.rgba(0, 0, 0, 0.4); border.width: 1
        }
      }

      Column {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - thumb.width - actionsRow.implicitWidth - parent.spacing * 2 - 20
        spacing: Style.space(2)
        Text {
          textFormat: Text.PlainText; text: row.cameraName
          color: root.foreground; font.family: root.fontFamily
          font.pixelSize: Style.font.body; font.bold: true
          elide: Text.ElideRight; width: parent.width
        }
        Text {
          textFormat: Text.PlainText
          text: row.stateDetail !== ""
            ? row.stateDetail
            : (row.relayActive ? "☁ Cloud relay ready" : (row.cameraDid ? row.cameraModel : "RTSP"))
          color: row.stateDetail !== "" ? row.stateColor : root.dim
          font.family: root.fontFamily; font.pixelSize: Style.font.caption
          elide: Text.ElideRight; width: parent.width
        }
      }

      Row {
        id: actionsRow
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(4)
        IconAction {
          glyph: "󰐊"; tooltip: strings.t("tooltip.play")
          accentColor: root.ok
          interactive: row.hasUrl
          onTriggered: row.play()
        }
        IconAction {
          glyph: row.alertOn ? "󰂚" : "󰂜"
          tooltip: row.alertOn ? strings.t("tooltip.alertOff") : strings.t("tooltip.alertOn")
          iconColor: row.alertOn ? root.accent : root.dim
          accentColor: root.accent
          shown: row.alertOn || hoverArea.containsMouse
          onTriggered: row.toggleAlerts()
        }
        IconAction {
          glyph: "󰏫"; tooltip: strings.t("tooltip.edit")
          shown: hoverArea.containsMouse
          onTriggered: row.edit()
        }
        IconAction {
          glyph: "󰕡"; tooltip: strings.t("tooltip.moveUp")
          shown: hoverArea.containsMouse && !row.isFirst
          onTriggered: row.moveUp()
        }
        IconAction {
          glyph: "󰕢"; tooltip: strings.t("tooltip.moveDown")
          shown: hoverArea.containsMouse && !row.isLast
          onTriggered: row.moveDown()
        }
        IconAction {
          glyph: "󰧧"; tooltip: strings.t("tooltip.delete")
          iconColor: root.urgent; accentColor: root.urgent
          shown: hoverArea.containsMouse
          onTriggered: row.deleteCamera()
        }
      }
    }

    MouseArea {
      id: hoverArea
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
      cursorShape: Qt.PointingHandCursor
    }
  }

  // Small square icon button
  component IconAction: Rectangle {
    id: act
    property string glyph: ""
    property string tooltip: ""
    property color iconColor: root.foreground
    property color accentColor: root.accent
    property bool interactive: true
    property bool shown: true
    signal triggered()
    width: act.glyph.length > 0 ? Style.space(32) : 0
    height: Style.space(32)
    visible: act.shown
    radius: Style.cornerRadius
    opacity: act.interactive ? 1 : 0.35
    color: actHover.containsMouse && act.interactive
      ? Qt.rgba(act.accentColor.r, act.accentColor.g, act.accentColor.b, 0.18)
      : "transparent"
    Text {
      anchors.centerIn: parent
      textFormat: Text.PlainText; text: act.glyph
      color: act.iconColor
      font.family: root.fontFamily; font.pixelSize: Style.font.body
    }
    ToolTip {
      visible: act.tooltip !== "" && actHover.containsMouse
      text: act.tooltip
      delay: 400
    }
    MouseArea {
      id: actHover
      anchors.fill: parent
      enabled: act.interactive
      hoverEnabled: true
      cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: if (act.interactive) act.triggered()
    }
  }
}