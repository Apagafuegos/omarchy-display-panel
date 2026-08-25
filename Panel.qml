import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Ui
import qs.Commons
import "Model.js" as Model

Panel {
  id: root
  moduleName: "display.panel"
  ipcTarget: "display.panel"
  manageIpc: false

  // manageIpc: false so this panel can own the single IpcHandler the target
  // permits — needed for the brightness + state methods below.
  property int brightnessPercent: 0
  property int pendingBrightnessPercent: 0
  property bool brightnessSetQueued: false
  property bool brightnessAvailable: false
  property string internalMonitor: ""
  property string externalMonitor: ""
  property string focusedMonitor: ""
  property bool internalEnabled: false
  property bool mirrorEnabled: false
  property string monitorScale: ""
  property var displays: []
  property int enabledDisplayCount: 0

  // Full hyprctl monitor data (position, scale, availableModes) powering the
  // refresh-rate and arrangement sections.
  property var displayDetails: []
  readonly property var arrangedDisplays: {
    var result = []
    for (var i = 0; i < displayDetails.length; i++) {
      var d = displayDetails[i]
      if (d && !d.disabled && Number(d.width) > 0 && Number(d.height) > 0) result.push(d)
    }
    return result
  }
  // The display the per-monitor controls (scale, refresh rate) target. Chosen
  // from the DISPLAY pill row; defaults to whichever monitor is focused so the
  // panel can be opened on any screen and still configure another one.
  property string targetMonitor: ""
  readonly property var targetDetails: {
    for (var i = 0; i < displayDetails.length; i++) {
      var d = displayDetails[i]
      if (d && d.name === targetMonitor) return d
    }
    return null
  }
  readonly property var hzValues: Model.availableHz(targetDetails)

  // Arrangement edits are staged here (monitor name -> {x, y}) and only pushed
  // to Hyprland when Apply is pressed.
  property var pendingLayout: ({})
  property bool arrangementDirty: false

  // Per-monitor settings persisted across sessions. Restored on startup and
  // whenever a display appears, mirroring how scale/font are remembered.
  readonly property string homeDir: Quickshell.env("HOME")
  readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || homeDir + "/.local/state") + "/omarchy"
  readonly property string stateFile: stateDir + "/display-panel.json"
  property var savedSettings: ({})
  property bool stateLoaded: false
  property var appliedMonitors: ({})

  // Carry sub-notch touchpad deltas between wheel events.
  property real wheelAccumulator: 0

  // Cursor model shared by keyboard and mouse. Sections:
  //   "brightness" - single slider row, selectedIndex = -1 sentinel
  //                  (mirrors Audio's slider rows). Only present if a
  //                  controllable backlight was detected.
  //   "scale"      - 6 Button scale presets; treated as a single
  //                  horizontal row from j/k's perspective. h/l moves
  //                  between presets, identical to bluetooth's header.
  //   "monitors"   - vertical display row list for enabling/disabling displays;
  //                  j/k walks each row.
  // Mouse hover on a target updates root state via the components' `hovered`
  // signal so keyboard cursor and pointer share one highlight.
  readonly property var scalePresets: ["1", "1.25", "1.6", "2", "3", "4"]
  readonly property var scaleValues: {
    if (targetDetails)
      return Model.availableScales(scalePresets, targetDetails.width, targetDetails.height)
    return scalePresets
  }
  property string focusSection: "scale"
  property int selectedIndex: 0
  property bool cursorActive: false

  // Text size slider — curated macOS-style notches (px). The panel snaps to
  // these stops; the CLI (omarchy-display-text-size) accepts any integer in range.
  readonly property var textSizeStops: [9, 10, 11, 12, 14, 16, 20]
  // While a change is in flight, the chosen stop index overrides the live
  // base-size so the knob doesn't snap back during the file round-trip. -1 =
  // no pending change; follow Style.font.baseSize.
  property int textSizePreviewIndex: -1

  // A text-size change reflows the whole panel (both font and spacing scale),
  // which slides rows under a stationary pointer and fires synthetic hover.
  // While true, hover is not allowed to hijack the keyboard focus section —
  // otherwise h/l on the text-size slider can jump focus to another row.
  property bool reflowingText: false
  function markReflowing() {
    root.reflowingText = true
    reflowSettle.restart()
  }

  readonly property var visibleSections: {
    var list = []
    if (brightnessAvailable) list.push("brightness")
    list.push("textsize")
    if (displays.length > 1) list.push("display")
    list.push("scale")
    list.push("refresh")
    if (displays.length > 1) list.push("monitors")
    return list
  }

  function sectionCount(section) {
    if (section === "brightness") return 0  // only the slider sentinel at -1
    if (section === "textsize") return 0    // slider sentinel at -1, like brightness
    if (section === "display") return displays.length
    if (section === "scale") return scaleValues.length
    if (section === "refresh") return hzValues.length
    if (section === "monitors") return displays.length
    return 0
  }

  function sectionIsSingleRow(section) {
    // brightness and text size are lone sliders; scale/refresh/arrange presets
    // sit horizontally.
    return section === "brightness" || section === "textsize" || section === "display"
        || section === "scale" || section === "refresh"
  }

  function sectionFirstIndex(section) {
    if (section === "brightness" || section === "textsize") return -1
    return 0
  }

  function moveCursor(delta) {
    var sections = visibleSections
    if (!sections || sections.length === 0) return
    var sIdx = sections.indexOf(focusSection)
    if (sIdx < 0) {
      focusSection = sections[0]
      selectedIndex = sectionFirstIndex(focusSection)
      return
    }
    var inSingleRow = sectionIsSingleRow(focusSection)
    var max = inSingleRow ? 0 : sectionCount(focusSection) - 1

    if (delta > 0) {
      if (!inSingleRow && selectedIndex < max) { selectedIndex = selectedIndex + 1; return }
      if (sIdx < sections.length - 1) {
        focusSection = sections[sIdx + 1]
        selectedIndex = sectionFirstIndex(focusSection)
      }
    } else {
      if (!inSingleRow && selectedIndex > 0) { selectedIndex = selectedIndex - 1; return }
      if (sIdx > 0) {
        var prev = sections[sIdx - 1]
        focusSection = prev
        // Coming up from below — land on the last navigable row of the prev
        // section, or its sentinel for single-row sections.
        selectedIndex = sectionIsSingleRow(prev) ? sectionFirstIndex(prev) : sectionCount(prev) - 1
      }
    }
  }

  // h/l: walks the scale, refresh-rate, and arrange preset rows; everywhere
  // else no-op because adjustBrightness handles horizontal motion on the
  // brightness slider.
  function moveCursorH(delta) {
    var count = 0
    if (focusSection === "display") count = displays.length
    else if (focusSection === "scale") count = scaleValues.length
    else if (focusSection === "refresh") count = hzValues.length
    else return
    var next = selectedIndex + delta
    if (next < 0) next = 0
    if (next > count - 1) next = count - 1
    selectedIndex = next
  }

  function adjustBrightness(delta) {
    if (focusSection !== "brightness") return
    if (!brightnessAvailable) return
    setBrightness(root.brightnessPercent + delta)
  }

  function activateCursor() {
    if (focusSection === "display" && selectedIndex >= 0 && selectedIndex < displays.length) {
      var display = displays[selectedIndex]
      if (display && display.name) root.targetMonitor = display.name
      return
    }
    if (focusSection === "scale" && selectedIndex >= 0 && selectedIndex < scaleValues.length) {
      setScale(scaleValues[selectedIndex])
      return
    }
    if (focusSection === "refresh" && selectedIndex >= 0 && selectedIndex < hzValues.length) {
      setRefresh(hzValues[selectedIndex].mode)
      return
    }
    if (focusSection === "monitors" && selectedIndex >= 0 && selectedIndex < displays.length) {
      var d = displays[selectedIndex]
      if (d) toggleDisplay(d.name, d.enabled)
    }
    // brightness: no separate action; the slider value is the action.
  }

  function clampCursor() {
    var sections = visibleSections
    if (!sections || !sections.length) return
    if (sections.indexOf(focusSection) < 0) {
      focusSection = sections[0]
      selectedIndex = sectionFirstIndex(focusSection)
      return
    }
    var count = sectionCount(focusSection)
    if (sectionIsSingleRow(focusSection)) {
      // brightness/text size use the -1 sentinel; scale clamps into the presets.
      if (focusSection === "brightness" || focusSection === "textsize") selectedIndex = -1
      else if (selectedIndex < 0 || selectedIndex >= count) selectedIndex = 0
      return
    }
    if (count === 0) {
      var sIdx = sections.indexOf(focusSection)
      focusSection = sIdx > 0 ? sections[sIdx - 1] : sections[0]
      selectedIndex = sectionFirstIndex(focusSection)
      return
    }
    if (selectedIndex > count - 1) selectedIndex = count - 1
    if (selectedIndex < 0) selectedIndex = 0
  }

  // Keep the keyboard-focused row inside the viewport when the panel grows
  // taller than its allotted height (lots of displays). Mirrors audio's
  // ensureCursorVisible helper.
  function ensureCursorVisible(item) {
    if (!item || !scrollArea) return
    var flick = scrollArea.contentItem
    if (!flick || flick.contentY === undefined) return
    var pt = item.mapToItem(flick.contentItem || flick, 0, 0)
    var top = pt.y
    var bottom = top + (item.height || 0)
    var viewTop = flick.contentY
    var viewBottom = viewTop + flick.height
    var margin = 6
    if (top < viewTop + margin) flick.contentY = Math.max(0, top - margin)
    else if (bottom > viewBottom - margin)
      flick.contentY = bottom + margin - flick.height
  }

  function brightnessIpc(percent) {
    var value = Number(percent)
    root.setBrightness(value)
    return "got " + root.pendingBrightnessPercent
  }

  function stateIpc() {
    return JSON.stringify({
      brightness: root.brightnessPercent,
      brightnessAvailable: root.brightnessAvailable,
      focusedMonitor: root.focusedMonitor,
      scale: root.monitorScale,
      displays: root.displays
    })
  }

  IpcHandler {
    target: "display.panel"

    function brightness(percent: string): string { return root.brightnessIpc(percent) }
    function state(): string { return root.stateIpc() }
    function open() { root.open() }
    function close() { root.close() }
    function toggle() { root.toggle() }
    function show() { root.open() }
    function hide() { root.close() }
  }

  function refresh() {
    if (!stateProc.running) stateProc.running = true
    if (!monitorsProc.running) monitorsProc.running = true
  }

  function setBrightness(value) {
    var percent = Model.clampBrightness(value)
    root.brightnessPercent = percent
    root.pendingBrightnessPercent = percent

    if (setBrightnessProc.running) {
      root.brightnessSetQueued = true
      return
    }

    root.brightnessSetQueued = false
    setBrightnessProc.command = ["omarchy-brightness-display", "--no-osd", "--monitor", root.focusedMonitor, percent + "%"]
    setBrightnessProc.running = true
  }

  function previewBrightness(value) {
    root.brightnessPercent = Model.clampBrightness(value)
    brightnessDebounce.restart()
  }

  function showBrightnessOsd(percent) {
    if (!bar || !bar.shell) return
    bar.shell.summon("omarchy.osd", JSON.stringify({
      icon: "brightness",
      value: percent
    }))
  }

  function normalizeScale(scale) {
    return Model.normalizeScale(scale)
  }

  function activeScaleIndex() {
    if (!targetDetails) return -1
    return Model.matchingScaleIndex(scaleValues, targetDetails.scale, targetDetails.width, targetDetails.height)
  }

  function effectiveScale(scale) {
    if (targetDetails) return Model.cleanScale(scale, targetDetails.width, targetDetails.height)
    return normalizeScale(scale)
  }

  // Playful mood-name for a given brightness percent. Bands intentionally
  // span ~10–20 points so casual tweaks change the label, while small
  // nudges within one band don't.
  function brightnessName(percent) {
    return Model.brightnessName(percent)
  }

  function updateDisplays(displaysJson) {
    var parsed = Model.parseDisplays(displaysJson)
    root.displays = parsed.displays
    root.enabledDisplayCount = parsed.enabledDisplayCount
  }

  function toggleDisplay(name, enabled) {
    if (!name) return
    if (enabled && root.enabledDisplayCount <= 1) return

    if (enabled) {
      actionProc.command = ["hyprctl", "eval",
        'hl.monitor({ output = ' + root.luaQuote(name) + ', disabled = true })']
    } else {
      actionProc.command = ["hyprctl", "eval",
        'hl.monitor({ output = ' + root.luaQuote(name) + ', mode = "preferred", position = "auto", scale = "auto" })']
    }
    if (!actionProc.running) actionProc.running = true
  }

  function buildMode(d) {
    return d.width + "x" + d.height + "@" + Number(d.refreshRate).toFixed(2) + "Hz"
  }

  // Apply one monitor rule through the compositor, escaping every value.
  function applyMonitorRule(name, mode, position, scale) {
    actionProc.command = ["hyprctl", "eval",
      'hl.monitor({ output = ' + root.luaQuote(name) + ', mode = ' + root.luaQuote(mode) + ', position = ' + root.luaQuote(position) + ', scale = ' + Number(scale) + ' })']
    if (!actionProc.running) actionProc.running = true
  }

  function setScale(scale) {
    // Scale values are user presets, but only ever apply a plain number.
    if (!/^[0-9]+(\.[0-9]+)?$/.test(String(scale))) return
    var d = targetDetails
    if (!d || !d.name) return
    var cleaned = Model.cleanScale(scale, d.width, d.height)
    if (!cleaned) return
    var mode = buildMode(d)
    applyMonitorRule(d.name, mode, d.x + "x" + d.y, cleaned)
    savedSettings[d.name] = { mode: mode, x: Number(d.x), y: Number(d.y), scale: Number(cleaned) }
    saveState()
  }

  // Switch the target monitor's mode (e.g. "1920x1080@144.00Hz") while
  // keeping its current position and scale.
  function setRefresh(modeToken) {
    var d = targetDetails
    if (!d || !d.name || !modeToken) return
    applyMonitorRule(d.name, modeToken, d.x + "x" + d.y, Number(d.scale))
    savedSettings[d.name] = { mode: modeToken, x: Number(d.x), y: Number(d.y), scale: Number(d.scale) }
    saveState()
  }

  // Wrap a value in a safe Lua string literal. Monitor names and mode strings
  // come from hyprctl (EDID/driver metadata), so backslashes and quotes must be
  // escaped before the value is interpolated into `hyprctl eval` Lua source.
  function luaQuote(value) {
    return '"' + String(value)
      .replace(/\\/g, "\\\\")
      .replace(/"/g, '\\"')
      .replace(/\n/g, "\\n")
      .replace(/\r/g, "\\r") + '"'
  }

  function logicalWidth(display) {
    return Math.round(Number(display.width) / Number(display.scale))
  }

  function logicalHeight(display) {
    return Math.round(Number(display.height) / Number(display.scale))
  }

  // Positions shown in the arrangement map: staged edits win, otherwise the
  // live Hyprland position.
  function layoutX(display) {
    var p = pendingLayout[display.name]
    return p ? Number(p.x) : Number(display.x)
  }

  function layoutY(display) {
    var p = pendingLayout[display.name]
    return p ? Number(p.y) : Number(display.y)
  }

  function mapToMapX(logicalX) {
    return arrangementMap.padding + (logicalX - arrangementMap.bounds.minX) * arrangementMap.mapScale
  }

  function mapToMapY(logicalY) {
    return arrangementMap.padding + (logicalY - arrangementMap.bounds.minY) * arrangementMap.mapScale
  }

  // Reposition every map card from the current logical layout. Used after the
  // layout changes so cards that were dragged (breaking their x/y bindings)
  // still land on their staged or live position.
  function syncMapCards() {
    for (var i = 0; i < mapRepeater.count; i++) {
      var card = mapRepeater.itemAt(i)
      if (!card) continue
      card.x = root.mapToMapX(root.layoutX(card.modelData))
      card.y = root.mapToMapY(root.layoutY(card.modelData))
    }
  }

  // Snap a dropped display flush against the nearest edge of another display,
  // aligning the cross-axis so the two always share a continuous boundary for
  // the pointer. Overlap is pushed out to the nearest non-overlapping side.
  function clampedPosition(display, x, y) {
    var width = logicalWidth(display)
    var height = logicalHeight(display)
    var best = null
    for (var i = 0; i < arrangedDisplays.length; i++) {
      var other = arrangedDisplays[i]
      if (!other || other.name === display.name) continue
      var ox = layoutX(other)
      var oy = layoutY(other)
      var ow = logicalWidth(other)
      var oh = logicalHeight(other)
      var candidates = [
        { x: ox - width, y: oy, d: Math.abs(x - (ox - width)) + Math.abs(y - oy) },
        { x: ox + ow, y: oy, d: Math.abs(x - (ox + ow)) + Math.abs(y - oy) },
        { x: ox, y: oy - height, d: Math.abs(x - ox) + Math.abs(y - (oy - height)) },
        { x: ox, y: oy + oh, d: Math.abs(x - ox) + Math.abs(y - (oy + oh)) }
      ]
      for (var j = 0; j < candidates.length; j++) {
        if (!best || candidates[j].d < best.d) best = candidates[j]
      }
    }
    var px = best ? best.x : x
    var py = best ? best.y : y

    // Safety net for multi-monitor overlaps after clamping.
    for (var pass = 0; pass < arrangedDisplays.length; pass++) {
      var moved = false
      for (var k = 0; k < arrangedDisplays.length; k++) {
        var blocker = arrangedDisplays[k]
        if (!blocker || blocker.name === display.name) continue
        var bx = layoutX(blocker)
        var by = layoutY(blocker)
        var bw = logicalWidth(blocker)
        var bh = logicalHeight(blocker)
        if (px >= bx + bw || px + width <= bx || py >= by + bh || py + height <= by) continue
        var exits = [
          { x: bx - width, y: by, d: (px + width - bx) + Math.abs(py - by) },
          { x: bx + bw, y: by, d: (bx + bw - px) + Math.abs(py - by) },
          { x: bx, y: by - height, d: (py + height - by) + Math.abs(px - bx) },
          { x: bx, y: by + bh, d: (by + bh - py) + Math.abs(px - bx) }
        ]
        var nearest = exits[0]
        for (var m = 1; m < exits.length; m++) if (exits[m].d < nearest.d) nearest = exits[m]
        px = nearest.x
        py = nearest.y
        moved = true
      }
      if (!moved) break
    }
    return { x: Math.round(px), y: Math.round(py) }
  }

  // Record a staged (unapplied) position for the dragged display.
  function stageArrangement(display, x, y) {
    if (!display || !display.name) return
    var pos = clampedPosition(display, x, y)
    var next = {}
    for (var name in pendingLayout) next[name] = pendingLayout[name]
    next[display.name] = { x: pos.x, y: pos.y }
    pendingLayout = next
    arrangementDirty = true
  }

  // Commit the staged arrangement to Hyprland in one eval and remember it.
  function applyArrangement() {
    var rules = []
    for (var name in pendingLayout) {
      var d = null
      for (var i = 0; i < arrangedDisplays.length; i++) {
        if (arrangedDisplays[i] && arrangedDisplays[i].name === name) { d = arrangedDisplays[i]; break }
      }
      if (!d) continue
      var p = pendingLayout[name]
      var mode = buildMode(d)
      rules.push('hl.monitor({ output = ' + root.luaQuote(name) + ', mode = ' + root.luaQuote(mode)
        + ', position = ' + root.luaQuote(p.x + "x" + p.y) + ', scale = ' + Number(d.scale) + ' })')
      savedSettings[name] = { mode: mode, x: Number(p.x), y: Number(p.y), scale: Number(d.scale) }
    }
    if (rules.length) {
      actionProc.command = ["hyprctl", "eval", rules.join("; ")]
      if (!actionProc.running) actionProc.running = true
    }
    pendingLayout = {}
    arrangementDirty = false
    saveState()
    syncMapCards()
  }

  function cancelArrangement() {
    pendingLayout = {}
    arrangementDirty = false
    syncMapCards()
  }

  function activeHzIndex() {
    var d = targetDetails
    if (d) return Model.matchingHzIndex(hzValues, d.refreshRate)
    return -1
  }

  function detailsFor(name) {
    for (var i = 0; i < displayDetails.length; i++) {
      if (displayDetails[i] && displayDetails[i].name === name) return displayDetails[i]
    }
    return null
  }

  function syncTargetMonitor() {
    if (!targetMonitor || !detailsFor(targetMonitor)) {
      targetMonitor = focusedMonitor || (displayDetails.length ? displayDetails[0].name : "")
    }
  }

  // ---- Persistence ----
  function loadState() {
    if (!stateReadProc.running) stateReadProc.running = true
  }

  // Apply remembered settings to any display present in this session, once per
  // display, so boot-time and hotplug both restore the layout.
  function applySavedState() {
    if (!stateLoaded || arrangementDirty) return
    for (var i = 0; i < displayDetails.length; i++) {
      var d = displayDetails[i]
      if (!d || d.disabled || Number(d.width) <= 0) continue
      if (appliedMonitors[d.name]) continue
      appliedMonitors[d.name] = true
      var saved = savedSettings[d.name]
      if (!saved) continue
      var currentMode = buildMode(d)
      if (saved.mode === currentMode
          && Math.abs(Number(saved.x) - Number(d.x)) < 1
          && Math.abs(Number(saved.y) - Number(d.y)) < 1
          && Math.abs(Number(saved.scale) - Number(d.scale)) < 0.01) continue
      applyMonitorRule(d.name, saved.mode, saved.x + "x" + saved.y, saved.scale)
    }
  }

  function saveState() {
    var json = JSON.stringify({ monitors: savedSettings })
    stateWriteProc.command = ["bash", "-c",
      "mkdir -p \"" + stateDir + "\" && cat > \"" + stateFile + "\" <<'EOF'\n" + json + "\nEOF"]
    if (!stateWriteProc.running) stateWriteProc.running = true
  }

  // ---- Text size (shell base font + GTK text-scaling, via one CLI) ----
  function nearestTextStop(px) {
    var best = 0
    var bestDist = 1e9
    for (var i = 0; i < textSizeStops.length; i++) {
      var d = Math.abs(textSizeStops[i] - px)
      if (d < bestDist) { bestDist = d; best = i }
    }
    return best
  }

  // Effective stop index: the pending choice while a change is in flight,
  // otherwise whatever Style's live base-size rounds to.
  function currentTextIndex() {
    return textSizePreviewIndex >= 0 ? textSizePreviewIndex : nearestTextStop(Style.font.baseSize)
  }

  // px shown in the header: the pending stop if any, else the true base-size
  // (which may be an off-notch value set from the CLI).
  function displayedTextPx() {
    return textSizePreviewIndex >= 0 ? textSizeStops[textSizePreviewIndex] : Style.font.baseSize
  }

  function setTextSize(px) {
    textScaleProc.command = ["omarchy-display-text-size", String(px)]
    if (!textScaleProc.running) textScaleProc.running = true
  }

  function adjustTextSize(deltaSteps) {
    var idx = currentTextIndex() + deltaSteps
    if (idx < 0) idx = 0
    if (idx > textSizeStops.length - 1) idx = textSizeStops.length - 1
    markReflowing()
    textSizePreviewIndex = idx
    setTextSize(textSizeStops[idx])
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Component.onCompleted: {
    refresh()
    loadState()
  }

  // KeyboardPanel primes focus at open-time, so SUPER-bound IPC summons land
  // with j/k ready to navigate. Keep a default landing point, but don't paint
  // the cursor until hover or the first navigation key.
  onOpenedChanged: {
    if (opened) {
      refresh()
      if (brightnessAvailable) {
        focusSection = "brightness"
        selectedIndex = -1
      } else {
        focusSection = "scale"
        selectedIndex = 0
      }
      cursorActive = false
    }
  }

  onBrightnessAvailableChanged: clampCursor()
  onDisplaysChanged: clampCursor()
  onScaleValuesChanged: clampCursor()
  onVisibleSectionsChanged: clampCursor()

  // Only poll while the panel is open; the bar glyph tracks monitor count via
  // Quickshell.screens, and open-time refresh + Component.onCompleted cover the
  // rest. External brightness changes are reflected whenever the panel is open.
  Timer {
    interval: 5000
    running: root.opened
    repeat: true
    onTriggered: root.refresh()
  }

  Process {
    id: stateProc
    command: ["omarchy-monitor-state"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var lines = String(text || "").split("\n")
        var brightness = String(lines[0] || "").trim()
        root.brightnessAvailable = brightness !== "unavailable" && brightness !== ""
        root.brightnessPercent = root.brightnessAvailable ? Math.max(0, Math.min(100, parseInt(brightness, 10))) : 0
        root.internalMonitor = String(lines[1] || "").trim()
        root.externalMonitor = String(lines[2] || "").trim()
        root.internalEnabled = String(lines[3] || "").trim() !== ""
        root.mirrorEnabled = String(lines[4] || "").trim() === root.externalMonitor && root.externalMonitor !== ""
        root.focusedMonitor = String(lines[5] || "").trim()
        root.monitorScale = root.normalizeScale(String(lines[6] || "").trim())
        root.updateDisplays(String(lines[7] || "[]").trim())
      }
    }
  }

  Process {
    id: monitorsProc
    command: ["hyprctl", "monitors", "all", "-j"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          root.displayDetails = JSON.parse(String(text || "[]"))
        } catch (e) {
          root.displayDetails = []
        }
        root.syncTargetMonitor()
        root.applySavedState()
        root.syncMapCards()
      }
    }
  }

  Process {
    id: stateReadProc
    command: ["bash", "-c", "cat \"" + root.stateFile + "\" 2>/dev/null || echo '{}'"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var parsed = JSON.parse(String(text || "{}"))
          root.savedSettings = parsed && parsed.monitors ? parsed.monitors : {}
        } catch (e) {
          root.savedSettings = {}
        }
        root.stateLoaded = true
        root.applySavedState()
      }
    }
  }

  Process {
    id: stateWriteProc
    stdout: StdioCollector { waitForEnd: true }
  }

  Timer {
    id: brightnessDebounce
    interval: 180
    repeat: false
    onTriggered: root.setBrightness(root.brightnessPercent)
  }

  Process {
    id: setBrightnessProc
    stdout: StdioCollector { waitForEnd: true }
    // Do NOT call refresh() after a brightness set completes. The local
    // brightnessPercent we just wrote is authoritative; re-reading via
    // `omarchy-brightness-display` races the hardware/driver and can
    // return an empty string, which the parser then coerces to 0 —
    // visible as a "bounce to zero" after h/l keypresses. External
    // brightness changes are still picked up by the 5s periodic refresh,
    // the open-time refresh, and Component.onCompleted.
    onRunningChanged: {
      if (running) return
      if (root.brightnessSetQueued) {
        root.setBrightness(root.pendingBrightnessPercent)
      }
    }
  }

  Process {
    id: actionProc
    stdout: StdioCollector { waitForEnd: true }
    onRunningChanged: if (!running) root.refresh()
  }

  // Applies text size via the CLI, which rewrites the shell override file;
  // Style picks the new base-size up through its own file watch, so there's
  // nothing to refresh here.
  Process {
    id: textScaleProc
    stdout: StdioCollector { waitForEnd: true }
  }

  // Clears the hover-suppression flag once the reflow triggered by a text-size
  // change has settled.
  Timer {
    id: reflowSettle
    interval: 300
    repeat: false
    onTriggered: root.reflowingText = false
  }

  // Once Style's base-size catches up to the pending choice, drop the preview
  // so the slider tracks the live value again. The change itself reflows the
  // panel, so suppress hover for a beat while it lands.
  Connections {
    target: Style
    function onFontBaseSizeChanged() {
      root.markReflowing()
      if (root.textSizePreviewIndex >= 0
          && root.nearestTextStop(Style.font.baseSize) === root.textSizePreviewIndex)
        root.textSizePreviewIndex = -1
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: Quickshell.screens.length > 1 ? "󰍺" : "󰍹"
    onPressed: function(b) { root.toggle() }
    onWheelMoved: function(delta) {
      if (!root.brightnessAvailable) return
      var wheel = Util.wheelSteps(root.wheelAccumulator, delta)
      root.wheelAccumulator = wheel.remainder
      if (wheel.steps === 0) return
      root.setBrightness(root.brightnessPercent + wheel.steps * 5)
      root.showBrightnessOsd(root.brightnessPercent)
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(380))
    contentHeight: panel.fittedContentHeight(panelColumn.implicitHeight, Style.space(560))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) root.cursorActive = true
        if (dy !== 0) root.moveCursor(dy)
        else if (dx !== 0) {
          if (root.focusSection === "brightness") root.adjustBrightness(dx * 5)
          else if (root.focusSection === "textsize") root.adjustTextSize(dx)
          else if (root.focusSection === "scale") root.moveCursorH(dx)
          else if (root.focusSection === "refresh") {
            var newIdx = root.selectedIndex + dx
            if (newIdx < 0) newIdx = 0
            if (newIdx >= root.hzValues.length) newIdx = root.hzValues.length - 1
            root.selectedIndex = newIdx
          }
        }
      }
      onActivateRequested: if (root.cursorActive) root.activateCursor()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      ScrollView {
        id: scrollArea
        anchors.fill: parent
        clip: true
        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
        ScrollBar.vertical.policy: panelColumn.implicitHeight > height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        Binding {
          target: scrollArea.contentItem
          property: "interactive"
          value: panelColumn.implicitHeight > scrollArea.height
        }

        Column {
          id: panelColumn
          width: scrollArea.availableWidth
          spacing: Style.space(14)

          // ---------- Hero: display icon · title/status ----------
          Item {
            width: parent.width
            implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight)

            Text {
              id: heroIcon
              text: root.displays.length > 1 ? "󰍺" : "󰍹"
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.display
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
            }

            Column {
              id: heroLabels
              anchors.left: heroIcon.right
              anchors.leftMargin: Style.space(14)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                text: "Display"
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
                elide: Text.ElideRight
                width: parent.width
              }

              Text {
                id: heroLabel
                text: {
                  if (root.brightnessAvailable) {
                    return root.brightnessName(brightnessSlider.dragging ? brightnessSlider.liveValue : root.brightnessPercent).toUpperCase()
                  }
                  return "FIXED BRIGHTNESS"
                }
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                font.letterSpacing: 1.2
                elide: Text.ElideRight
                width: parent.width
              }
            }
          }

          // ---------- Brightness ----------
          PanelSeparator {
            visible: root.brightnessAvailable
            foreground: root.bar.foreground
          }

          Column {
            visible: root.brightnessAvailable
            width: parent.width
            spacing: Style.space(6)

            Item {
              width: parent.width
              implicitHeight: Math.max(brightnessHeader.implicitHeight, brightnessPercent.implicitHeight)

              PanelSectionHeader {
                id: brightnessHeader
                text: "BRIGHTNESS"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: brightnessPercent
                text: Math.round(brightnessSlider.dragging ? brightnessSlider.liveValue : root.brightnessPercent) + "%"
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.right: parent.right
                anchors.rightMargin: Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            CursorSurface {
              id: brightnessRow
              width: parent.width
              height: brightnessSlider.implicitHeight + Style.spacing.controlGap
              hasCursor: root.cursorActive && root.focusSection === "brightness" && root.selectedIndex === -1
              onHasCursorChanged: if (hasCursor) root.ensureCursorVisible(brightnessRow)
              foreground: root.bar.foreground
              outline: true

              PanelSlider {
                id: brightnessSlider
                bar: root.bar
                anchors.fill: parent
                anchors.leftMargin: Style.space(6)
                anchors.rightMargin: Style.space(6)
                minimum: 1
                maximum: 100
                step: 1
                value: root.brightnessPercent
                integer: true
                onMoved: function(v) { root.previewBrightness(v) }
                onReleased: function(v) {
                  brightnessDebounce.stop()
                  root.setBrightness(v)
                }
              }

              HoverHandler {
                onHoveredChanged: if (hovered && !root.reflowingText) {
                  root.cursorActive = true
                  root.focusSection = "brightness"
                  root.selectedIndex = -1
                }
              }
            }
          }

          // ---------- Text size ----------
          PanelSeparator {
            foreground: root.bar.foreground
          }

          Column {
            width: parent.width
            spacing: Style.space(6)

            Item {
              width: parent.width
              implicitHeight: Math.max(textSizeHeader.implicitHeight, textSizePx.implicitHeight)

              PanelSectionHeader {
                id: textSizeHeader
                text: "TEXT SIZE"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: textSizePx
                text: (textSizeSlider.dragging
                       ? root.textSizeStops[Math.round(textSizeSlider.liveValue)]
                       : root.displayedTextPx()) + "px"
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.right: parent.right
                anchors.rightMargin: Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            CursorSurface {
              id: textSizeRow
              width: parent.width
              height: textSizeSlider.implicitHeight + Style.spacing.controlGap
              hasCursor: root.cursorActive && root.focusSection === "textsize" && root.selectedIndex === -1
              onHasCursorChanged: if (hasCursor) root.ensureCursorVisible(textSizeRow)
              foreground: root.bar.foreground
              outline: true

              PanelSlider {
                id: textSizeSlider
                bar: root.bar
                anchors.fill: parent
                anchors.leftMargin: Style.space(6)
                anchors.rightMargin: Style.space(6)
                minimum: 0
                maximum: root.textSizeStops.length - 1
                step: 1
                integer: true
                tickCount: root.textSizeStops.length
                value: root.currentTextIndex()
                onReleased: function(v) { root.setTextSize(root.textSizeStops[Math.round(v)]) }
              }

              HoverHandler {
                onHoveredChanged: if (hovered && !root.reflowingText) {
                  root.cursorActive = true
                  root.focusSection = "textsize"
                  root.selectedIndex = -1
                }
              }
            }
          }

          // ---------- Target display ----------
          PanelSeparator {
            visible: root.displays.length > 1
            foreground: root.bar.foreground
          }

          Column {
            width: parent.width
            spacing: Style.space(10)
            visible: root.displays.length > 1

            Item {
              width: parent.width
              implicitHeight: targetHeader.implicitHeight

              PanelSectionHeader {
                id: targetHeader
                text: "DISPLAY"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Grid {
              id: targetRow
              width: parent.width
              columns: root.displays.length
              spacing: Style.spacing.xs

              readonly property real cellWidth: root.displays.length > 0
                ? (width - spacing * (columns - 1)) / columns
                : 0

              Repeater {
                model: root.displays

                DisplayPill {
                  required property var modelData
                  required property int index

                  displayName: modelData.name
                  displayIndex: index
                  width: targetRow.cellWidth
                }
              }
            }
          }

          // ---------- Scale ----------
          PanelSeparator {
            foreground: root.bar.foreground
          }

          Column {
            width: parent.width
            spacing: Style.space(10)

            Item {
              width: parent.width
              implicitHeight: Math.max(scaleHeader.implicitHeight, scaleMonitor.implicitHeight)

              PanelSectionHeader {
                id: scaleHeader
                text: "SCALE"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              // Name the monitor SCALE targets, since it only applies to the
              // selected one.
              Text {
                id: scaleMonitor
                text: root.targetMonitor
                textFormat: Text.PlainText
                // Only worth naming when more than one display is in play.
                visible: root.targetMonitor !== "" && root.enabledDisplayCount > 1
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.right: parent.right
                anchors.rightMargin: Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Grid {
              id: scaleRow
              width: parent.width
              columns: root.scaleValues.length
              spacing: Style.spacing.xs

              readonly property real cellWidth: root.scaleValues.length > 0
                ? (width - spacing * (columns - 1)) / columns
                : 0

              Repeater {
                model: root.scaleValues

                ScalePill {
                  required property string modelData
                  required property int index

                  scaleValue: modelData
                  scaleIndex: index
                  width: scaleRow.cellWidth
                }
              }
            }
          }

          // ---------- Refresh rate ----------
          PanelSeparator {
            visible: root.hzValues.length > 0
            foreground: root.bar.foreground
          }

          Column {
            width: parent.width
            spacing: Style.space(10)
            visible: root.hzValues.length > 0

            Item {
              width: parent.width
              implicitHeight: Math.max(hzHeader.implicitHeight, hzMonitor.implicitHeight)

              PanelSectionHeader {
                id: hzHeader
                text: "REFRESH RATE"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: hzMonitor
                text: root.targetMonitor
                textFormat: Text.PlainText
                visible: root.targetMonitor !== "" && root.enabledDisplayCount > 1
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.right: parent.right
                anchors.rightMargin: Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Grid {
              id: hzRow
              width: parent.width
              columns: Math.max(root.hzValues.length, 1)
              spacing: Style.spacing.xs

              readonly property real cellWidth: root.hzValues.length > 0
                ? (width - spacing * (columns - 1)) / columns
                : 0

              Repeater {
                model: root.hzValues

                HzPill {
                  required property var modelData
                  required property int index

                  hzEntry: modelData
                  hzIndex: index
                  width: hzRow.cellWidth
                }
              }
            }
          }

          // ---------- Arrange ----------
          PanelSeparator {
            visible: root.enabledDisplayCount > 1
            foreground: root.bar.foreground
          }

          Column {
            width: parent.width
            spacing: Style.space(10)
            visible: root.enabledDisplayCount > 1

            Item {
              width: parent.width
              implicitHeight: Math.max(arrangeHeader.implicitHeight, arrangeMonitor.implicitHeight)

              PanelSectionHeader {
                id: arrangeHeader
                text: "ARRANGE DISPLAYS"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                id: arrangeMonitor
                text: "DRAG TO MOVE"
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                anchors.right: parent.right
                anchors.rightMargin: Style.space(6)
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Rectangle {
              id: arrangementMap
              width: parent.width
              height: Style.space(170)
              radius: Math.max(4, Style.cornerRadius)
              color: Style.hoverFillFor(root.bar.foreground, Color.accent)
              border.width: 1
              border.color: Qt.rgba(root.bar.foreground.r, root.bar.foreground.g, root.bar.foreground.b, 0.22)
              clip: true

              readonly property real padding: Style.space(10)
              readonly property var bounds: {
                var minX = Infinity
                var minY = Infinity
                var maxX = -Infinity
                var maxY = -Infinity
                var maxWidth = 1
                var maxHeight = 1
                for (var i = 0; i < root.arrangedDisplays.length; i++) {
                  var d = root.arrangedDisplays[i]
                  var w = root.logicalWidth(d)
                  var h = root.logicalHeight(d)
                  var dx = root.layoutX(d)
                  var dy = root.layoutY(d)
                  minX = Math.min(minX, dx)
                  minY = Math.min(minY, dy)
                  maxX = Math.max(maxX, dx + w)
                  maxY = Math.max(maxY, dy + h)
                  maxWidth = Math.max(maxWidth, w)
                  maxHeight = Math.max(maxHeight, h)
                }
                if (!isFinite(minX)) return { minX: 0, minY: 0, width: 1, height: 1 }
                return {
                  minX: minX - maxWidth,
                  minY: minY - maxHeight,
                  width: maxX - minX + maxWidth * 2,
                  height: maxY - minY + maxHeight * 2
                }
              }
              readonly property real mapScale: Math.max(0.01, Math.min(
                (width - padding * 2) / bounds.width,
                (height - padding * 2) / bounds.height))

              Repeater {
                id: mapRepeater
                model: root.arrangedDisplays

                Rectangle {
                  id: displayCard
                  required property var modelData
                  required property int index

                  // Drag updates x/y directly, so cards are positioned
                  // imperatively instead of via a binding.
                  width: Math.max(Style.space(58), root.logicalWidth(modelData) * arrangementMap.mapScale)
                  height: Math.max(Style.space(40), root.logicalHeight(modelData) * arrangementMap.mapScale)
                  Component.onCompleted: {
                    x = root.mapToMapX(root.layoutX(modelData))
                    y = root.mapToMapY(root.layoutY(modelData))
                  }
                  radius: Math.max(3, Style.cornerRadius / 2)
                  color: modelData.focused
                    ? Style.selectedFillFor(root.bar.foreground, Color.accent)
                    : Qt.rgba(root.bar.foreground.r, root.bar.foreground.g, root.bar.foreground.b, 0.08)
                  border.width: modelData.focused || displayDrag.containsMouse ? 2 : 1
                  border.color: modelData.focused ? Color.accent : root.bar.foreground
                  z: displayDrag.pressed ? 2 : 1

                  Column {
                    anchors.centerIn: parent
                    width: parent.width - Style.space(8)
                    spacing: Style.space(2)

                    Text {
                      width: parent.width
                      text: String(index + 1)
                      color: root.bar.foreground
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.body
                      font.bold: true
                      horizontalAlignment: Text.AlignHCenter
                    }

                    Text {
                      width: parent.width
                      text: modelData.name
                      textFormat: Text.PlainText
                      color: Qt.darker(root.bar.foreground, 1.25)
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.caption
                      horizontalAlignment: Text.AlignHCenter
                      elide: Text.ElideMiddle
                    }
                  }

                  MouseArea {
                    id: displayDrag
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: pressed ? Qt.ClosedHandCursor : Qt.OpenHandCursor
                    drag.target: displayCard
                    drag.axis: Drag.XAndYAxis
                    drag.minimumX: arrangementMap.padding
                    drag.maximumX: arrangementMap.width - displayCard.width - arrangementMap.padding
                    drag.minimumY: arrangementMap.padding
                    drag.maximumY: arrangementMap.height - displayCard.height - arrangementMap.padding
                    onReleased: {
                      var x = arrangementMap.bounds.minX
                        + (displayCard.x - arrangementMap.padding) / arrangementMap.mapScale
                      var y = arrangementMap.bounds.minY
                        + (displayCard.y - arrangementMap.padding) / arrangementMap.mapScale
                      root.stageArrangement(modelData, x, y)
                      displayCard.x = root.mapToMapX(root.layoutX(modelData))
                      displayCard.y = root.mapToMapY(root.layoutY(modelData))
                    }
                  }
                }
              }
            }

            Row {
              width: parent.width
              spacing: Style.spacing.xs
              visible: root.arrangementDirty

              Button {
                text: "Apply"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                fontSize: Style.font.body
                horizontalPadding: Style.spacing.sm
                verticalPadding: Style.spacing.controlPaddingY
                bordered: true
                width: parent.width * 0.6
                onClicked: root.applyArrangement()
              }

              Button {
                text: "Cancel"
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                fontSize: Style.font.body
                horizontalPadding: Style.spacing.sm
                verticalPadding: Style.spacing.controlPaddingY
                bordered: true
                width: parent.width * 0.4
                onClicked: root.cancelArrangement()
              }
            }
          }

          // ---------- Monitors ----------
          PanelSeparator {
            visible: root.displays.length > 1
            foreground: root.bar.foreground
          }

          Column {
            width: parent.width
            spacing: Style.space(10)
            visible: root.displays.length > 1

            PanelSectionHeader {
              text: "DISPLAYS"
              foreground: root.bar.foreground
              fontFamily: root.bar.fontFamily
            }

            Repeater {
              model: root.displays

              MonitorRow {
                required property var modelData
                required property int index

                width: panelColumn.width
                display: modelData
                rowIndex: index
              }
            }
          }

          Item {
            width: parent.width
            height: Style.space(4)
          }
        }
      }
    }
  }

  component ScalePill: Button {
    id: pill
    required property string scaleValue
    required property int scaleIndex

    text: root.effectiveScale(scaleValue) + "x"
    fontSize: Style.font.caption
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    horizontalPadding: Style.spacing.sm
    verticalPadding: Style.spacing.controlPaddingY
    bordered: true

    active: root.activeScaleIndex() === scaleIndex
    hasCursor: root.cursorActive && root.focusSection === "scale" && root.selectedIndex === scaleIndex

    onClicked: root.setScale(scaleValue)
    onHovered: function(isHovered) {
      if (!isHovered || root.reflowingText) return
      root.cursorActive = true
      root.focusSection = "scale"
      root.selectedIndex = pill.scaleIndex
    }
  }

  component DisplayPill: Button {
    id: pill
    required property string displayName
    required property int displayIndex

    text: displayName
    fontSize: Style.font.caption
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    horizontalPadding: Style.spacing.xs
    verticalPadding: Style.spacing.controlPaddingY
    bordered: true

    active: root.targetMonitor === displayName
    hasCursor: root.cursorActive && root.focusSection === "display" && root.selectedIndex === displayIndex

    onClicked: root.targetMonitor = displayName
    onHovered: function(isHovered) {
      if (!isHovered || root.reflowingText) return
      root.cursorActive = true
      root.focusSection = "display"
      root.selectedIndex = pill.displayIndex
    }
  }

  component HzPill: Button {
    id: pill
    required property var hzEntry
    required property int hzIndex

    text: hzEntry.label + "Hz"
    fontSize: Style.font.caption
    foreground: root.bar.foreground
    fontFamily: root.bar.fontFamily
    horizontalPadding: Style.spacing.sm
    verticalPadding: Style.spacing.controlPaddingY
    bordered: true

    active: root.activeHzIndex() === hzIndex
    hasCursor: root.cursorActive && root.focusSection === "refresh" && root.selectedIndex === hzIndex

    onClicked: root.setRefresh(hzEntry.mode)
    onHovered: function(isHovered) {
      if (!isHovered) return
      root.cursorActive = true
      root.focusSection = "refresh"
      root.selectedIndex = pill.hzIndex
    }
  }

  component MonitorRow: CursorSurface {
    id: monitorRow
    required property var display
    required property int rowIndex

    readonly property bool isFocused: display && display.focused
    readonly property bool canToggle: display && (!display.enabled || root.enabledDisplayCount > 1)

    hasCursor: root.cursorActive && root.focusSection === "monitors" && root.selectedIndex === rowIndex
    onHasCursorChanged: if (hasCursor) root.ensureCursorVisible(monitorRow)
    current: isFocused
    foreground: root.bar.foreground
    fill: Style.hoverFillFor(root.bar.foreground, Color.accent)
    currentFill: Style.selectedFillFor(root.bar.foreground, Color.accent)
    implicitHeight: monitorInner.implicitHeight + Style.spacing.xl
    opacity: canToggle ? 1.0 : 0.45

    Row {
      id: monitorInner
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(6)
      anchors.rightMargin: Style.space(6)
      spacing: Style.space(8)

      Text {
        text: "󰍹"
        color: root.bar.foreground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.title
        width: Style.space(22)
        horizontalAlignment: Text.AlignHCenter
        anchors.verticalCenter: parent.verticalCenter
      }

      Text {
        text: monitorRow.display.name + (monitorRow.display.focused ? " · focused" : "")
        textFormat: Text.PlainText
        color: root.bar.foreground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
        width: parent.width - Style.space(22) - Style.space(14) - Style.space(16)
        anchors.verticalCenter: parent.verticalCenter
      }

      Text {
        text: monitorRow.display.enabled ? "󰄬" : ""
        color: root.bar.foreground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.subtitle
        width: Style.space(14)
        horizontalAlignment: Text.AlignRight
        anchors.verticalCenter: parent.verticalCenter
      }
    }

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: monitorRow.canToggle ? Qt.PointingHandCursor : Qt.ArrowCursor
      onContainsMouseChanged: if (containsMouse && !root.reflowingText) {
        root.cursorActive = true
        root.focusSection = "monitors"
        root.selectedIndex = monitorRow.rowIndex
      }
      onClicked: if (monitorRow.canToggle) root.toggleDisplay(monitorRow.display.name, monitorRow.display.enabled)
    }
  }
}
