import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import Quickshell.Services.Mpris
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// YouTube Music (Pear Desktop) background controller bar widget & panel.
// Communicates with Pear Desktop's local loopback API server (127.0.0.1) via
// bin/ytm-ctl.py for full background control (transport, seek, volume, likes,
// shuffle, repeat, queue management, and live search) and falls back to MPRIS
// when the API server is not yet enabled.
Panel {
  id: root
  moduleName: "io.github.carloj005.youtube-music"
  ipcTarget: "io.github.carloj005.youtube-music"

  readonly property string helperPath: String(Qt.resolvedUrl("bin/ytm-ctl.py")).replace(/^file:\/\//, "")

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // ---------- User settings (hot-reloaded from shell.json) ----------
  readonly property int apiPort: Model.clampPort(setting("apiPort", 26538))
  readonly property bool showBarTitle: setting("showBarTitle", false) === true
  readonly property bool backgroundPollingEnabled: setting("backgroundPollingEnabled", true) === true
  readonly property int pollIntervalSec: Math.round(Model.clampNumber(setting("pollIntervalSec", 3), 2, 30, 3))
  readonly property int artSize: Math.round(Model.clampNumber(setting("artSize", 88), 56, 128, 88))
  readonly property bool youtubeAccent: setting("youtubeAccent", true) === true

  // ---------- Theme palette ----------
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color dim: Qt.darker(foreground, 1.45)
  readonly property color subtle: Qt.darker(foreground, 1.75)
  readonly property color accentColor: youtubeAccent ? "#ff0033" : Commons.Color.accent
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // ---------- Live API & app state ----------
  property bool appRunning: false
  property var appPids: []
  property bool windowExists: false
  property bool windowVisible: false
  property bool configApiEnabled: false
  property bool configBackgroundEnabled: false
  property bool apiReachable: false
  property bool authRequired: false

  property var apiSong: Model.normalizeSong(null)
  property int apiVolume: 100
  property bool apiMuted: false
  property string likeState: "INDIFFERENT"
  property string repeatMode: "NONE"
  property bool shuffle: false
  property var queueItems: []
  property int queueCurrentIndex: -1
  property bool queueAutoPlaying: false

  // ---------- Search & panel UI state ----------
  property string activeTab: "player"
  property string searchQuery: ""
  property var searchResults: []
  property bool searchLoading: false
  property bool searchAttempted: false
  property bool setupBusy: false
  property string feedbackText: ""
  property bool feedbackIsError: false

  // Interactive slider & keyboard state
  property real livePosition: 0
  property bool seeking: false
  property int liveVolume: 100
  property bool draggingVolume: false
  property real wheelAccumulator: 0
  property bool cursorActive: false
  property int queueCursor: 0
  property int searchCursor: 0

  // Pending action coalescing (keeps latest rapid slider change)
  property var pendingActionArgs: null
  property string pendingFeedback: ""

  // ---------- MPRIS fallback (only matches YouTube Music) ----------
  readonly property var mprisPlayers: Mpris.players ? Mpris.players.values : []
  readonly property var mprisPlayer: {
    for (var i = 0; i < mprisPlayers.length; i++) {
      var p = mprisPlayers[i]
      if (Model.isYoutubeMusicMpris(p, root.appPids)) return p
    }
    return null
  }

  readonly property var mprisSong: {
    if (!mprisPlayer) return Model.normalizeSong(null)
    return Model.normalizeSong({
      title: mprisPlayer.trackTitle || "",
      artist: mprisPlayer.trackArtist || "",
      album: mprisPlayer.trackAlbum || "",
      duration: mprisPlayer.length ? Number(mprisPlayer.length) : 0,
      elapsed: mprisPlayer.positionSupported ? Number(mprisPlayer.position) : 0,
      isPaused: !mprisPlayer.isPlaying,
      artUrl: mprisPlayer.trackArtUrl || ""
    })
  }

  // ---------- Unified effective playback state ----------
  readonly property var effectiveSong: apiReachable ? apiSong : mprisSong
  readonly property bool hasTrack: !!(effectiveSong && effectiveSong.hasTrack)
  readonly property bool playing: hasTrack && !effectiveSong.isPaused
  readonly property real trackLength: effectiveSong ? effectiveSong.duration : 0
  readonly property bool canSeek: apiReachable
    ? (hasTrack && trackLength > 0)
    : !!(mprisPlayer && mprisPlayer.canSeek && mprisPlayer.positionSupported && trackLength > 0)
  readonly property bool hasProgress: hasTrack && trackLength > 0

  readonly property var upNextItem: {
    if (!apiReachable || !Array.isArray(queueItems) || queueItems.length === 0) return null
    var nextIdx = queueCurrentIndex >= 0 ? queueCurrentIndex + 1 : -1
    if (nextIdx >= 0 && nextIdx < queueItems.length) return queueItems[nextIdx]
    return null
  }

  readonly property string barTitleLabel: (!bar || !bar.vertical) && showBarTitle && hasTrack
    ? Model.compactBarTitle(effectiveSong.title)
    : ""

  readonly property string statusBadgeText: apiReachable
    ? strings.t("status.api")
    : (authRequired
      ? strings.t("status.authRequired")
      : (mprisPlayer ? strings.t("status.mpris") : strings.t("status.offline")))

  readonly property color statusDotColor: apiReachable
    ? accentColor
    : (mprisPlayer ? foreground : subtle)

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // ---------- Helper command runners ----------
  function showFeedback(message, isError) {
    feedbackText = Model.sanitizeText(message, 140)
    feedbackIsError = !!isError
    feedbackClearTimer.restart()
  }

  function applySnapshot(raw) {
    try {
      var data = JSON.parse(raw || "{}")
      if (!data || typeof data !== "object") return
      if (data.appRunning !== undefined) appRunning = !!data.appRunning
      if (Array.isArray(data.appPids)) appPids = data.appPids
      if (data.windowExists !== undefined) windowExists = !!data.windowExists
      if (data.windowVisible !== undefined) windowVisible = !!data.windowVisible
      if (data.configApiEnabled !== undefined) configApiEnabled = !!data.configApiEnabled
      if (data.configBackgroundEnabled !== undefined) configBackgroundEnabled = !!data.configBackgroundEnabled
      if (data.apiReachable !== undefined) apiReachable = !!data.apiReachable
      if (data.authRequired !== undefined) authRequired = !!data.authRequired

      if (data.apiReachable) {
        apiSong = Model.normalizeSong(data.song)
        var vol = Model.normalizeVolume(data.volume)
        apiVolume = vol.volume
        apiMuted = vol.muted
        if (!draggingVolume) liveVolume = vol.volume
        likeState = Model.normalizeLikeState(data.likeState)
        repeatMode = Model.normalizeRepeatMode(data.repeatMode)
        if (data.shuffle && typeof data.shuffle === "object" && data.shuffle.state !== undefined) {
          shuffle = !!data.shuffle.state
        }
        if (!seeking) livePosition = apiSong.elapsed
        if (data.queue !== undefined && data.queue !== null) {
          var q = Model.normalizeQueue(data.queue)
          queueItems = q.items
          queueCurrentIndex = q.currentIndex
          queueAutoPlaying = q.autoPlaying
          if (queueCursor >= queueItems.length) queueCursor = Math.max(0, queueItems.length - 1)
        }
      } else if (!seeking && mprisPlayer && mprisPlayer.positionSupported) {
        livePosition = Number(mprisPlayer.position) || 0
      }
    } catch (e) {
      // Ignore malformed output from an interrupted process.
    }
  }

  function requestSnapshot(includeQueue) {
    if (snapshotProc.running) return
    var cmd = [helperPath, "--port", String(apiPort), "snapshot"]
    if (includeQueue) cmd.push("--include-queue")
    snapshotProc.command = cmd
    snapshotProc.running = true
  }

  function runApiAction(actionArgs, feedbackMessage) {
    var cmd = [helperPath, "--port", String(apiPort), "action"].concat(actionArgs)
    if (opened && (activeTab === "queue" || activeTab === "player")) cmd.push("--include-queue")
    if (actionProc.running) {
      pendingActionArgs = cmd
      pendingFeedback = feedbackMessage || ""
      return
    }
    actionProc.feedbackOnSuccess = feedbackMessage || ""
    actionProc.command = cmd
    actionProc.running = true
  }

  function runWindowCommand(subcommandArgs, onDoneNotice) {
    if (windowProc.running) return
    setupBusy = true
    windowProc.doneNotice = onDoneNotice || ""
    windowProc.command = [helperPath, "--port", String(apiPort)].concat(subcommandArgs)
    windowProc.running = true
  }

  function performSearch(queryText) {
    var clean = Model.sanitizeText(queryText, 160)
    searchQuery = clean
    if (!clean || !apiReachable) return
    searchLoading = true
    searchAttempted = true
    searchCursor = 0
    if (searchProc.running) searchProc.running = false
    searchProc.command = [helperPath, "--port", String(apiPort), "search", clean]
    searchProc.running = true
  }

  // ---------- Unified playback & app controls ----------
  function togglePlayPause() {
    if (apiReachable) {
      runApiAction(["toggle-play"])
    } else if (mprisPlayer) {
      if (mprisPlayer.canTogglePlaying) mprisPlayer.togglePlaying()
      else if (mprisPlayer.isPlaying && mprisPlayer.canPause) mprisPlayer.pause()
      else if (!mprisPlayer.isPlaying && mprisPlayer.canPlay) mprisPlayer.play()
    }
  }

  function nextTrack() {
    if (apiReachable) runApiAction(["next"])
    else if (mprisPlayer && mprisPlayer.canGoNext) mprisPlayer.next()
  }

  function previousTrack() {
    if (apiReachable) runApiAction(["previous"])
    else if (mprisPlayer && mprisPlayer.canGoPrevious) mprisPlayer.previous()
  }

  function seekTo(seconds) {
    var target = Model.clampNumber(seconds, 0, Math.max(0, trackLength), 0)
    livePosition = target
    if (apiReachable) {
      runApiAction(["seek-to", String(Math.round(target))])
    } else if (mprisPlayer && mprisPlayer.canSeek) {
      mprisPlayer.position = target
    }
  }

  function seekRelative(deltaSeconds) {
    if (!canSeek) return
    if (apiReachable) {
      var target = Model.clampNumber(livePosition + deltaSeconds, 0, Math.max(0, trackLength), 0)
      livePosition = target
      if (deltaSeconds < 0) runApiAction(["go-back", String(Math.abs(deltaSeconds))])
      else runApiAction(["go-forward", String(deltaSeconds)])
    } else {
      seekTo(livePosition + deltaSeconds)
    }
  }

  function setVolume(vol) {
    if (!apiReachable) return
    var clamped = Math.round(Model.clampNumber(vol, 0, 100, 100))
    liveVolume = clamped
    apiVolume = clamped
    runApiAction(["set-volume", String(clamped)])
  }

  function toggleMute() {
    if (!apiReachable) return
    apiMuted = !apiMuted
    runApiAction(["toggle-mute"])
  }

  function toggleLike() {
    if (!apiReachable) return
    likeState = likeState === "LIKE" ? "INDIFFERENT" : "LIKE"
    runApiAction(["like"])
  }

  function toggleDislike() {
    if (!apiReachable) return
    likeState = likeState === "DISLIKE" ? "INDIFFERENT" : "DISLIKE"
    runApiAction(["dislike"])
  }

  function toggleShuffle() {
    if (apiReachable) {
      shuffle = !shuffle
      runApiAction(["shuffle"])
    } else if (mprisPlayer && mprisPlayer.shuffleSupported) {
      mprisPlayer.shuffle = !mprisPlayer.shuffle
    }
  }

  function cycleRepeat() {
    if (apiReachable) {
      repeatMode = repeatMode === "NONE" ? "ALL" : (repeatMode === "ALL" ? "ONE" : "NONE")
      runApiAction(["switch-repeat"])
    } else if (mprisPlayer && mprisPlayer.loopSupported) {
      var cur = mprisPlayer.loopState
      mprisPlayer.loopState = cur === MprisLoopState.None
        ? MprisLoopState.Playlist
        : (cur === MprisLoopState.Playlist ? MprisLoopState.Track : MprisLoopState.None)
    }
  }

  function queueJump(queueIndex) {
    if (!apiReachable) return
    runApiAction(["queue-jump", String(queueIndex)])
  }

  function queueRemove(queueIndex) {
    if (!apiReachable) return
    runApiAction(["queue-remove", String(queueIndex)])
  }

  function queueMove(fromIndex, toIndex) {
    if (!apiReachable || fromIndex === toIndex || toIndex < 0) return
    runApiAction(["queue-move", String(fromIndex), String(toIndex)])
  }

  function queueClear() {
    if (!apiReachable) return
    runApiAction(["queue-clear"], strings.t("feedback.queueCleared"))
  }

  function queueAdd(videoId, insertPosition, title) {
    var safeId = Model.sanitizeVideoId(videoId)
    if (!apiReachable || !safeId) return
    var key = insertPosition === "INSERT_AFTER_CURRENT_VIDEO" ? "feedback.addedNext" : "feedback.addedEnd"
    runApiAction(["queue-add", safeId, insertPosition], strings.t(key).arg(Model.sanitizeText(title, 60)))
  }

  function playVideo(videoId, title) {
    var safeId = Model.sanitizeVideoId(videoId)
    if (!apiReachable || !safeId) return
    runApiAction(["play-video", safeId], strings.t("feedback.playing").arg(Model.sanitizeText(title, 60)))
  }

  function switchTab(tabName) {
    activeTab = tabName
    cursorActive = false
    if (tabName === "queue" && apiReachable) requestSnapshot(true)
    if (tabName === "search" && panel.loadedContent && panel.loadedContent.searchInput) {
      Qt.callLater(function() {
        if (root.opened && root.activeTab === "search" && panel.loadedContent && panel.loadedContent.searchInput) {
          panel.loadedContent.searchInput.forceActiveFocus()
        }
      })
    }
  }

  function focusSearchInput() {
    switchTab("search")
  }

  function moveListCursor(delta) {
    if (activeTab === "queue") {
      if (queueItems.length === 0) return
      cursorActive = true
      queueCursor = Math.max(0, Math.min(queueItems.length - 1, queueCursor + delta))
      if (panel.loadedContent && panel.loadedContent.queueListView) {
        panel.loadedContent.queueListView.positionViewAtIndex(queueCursor, ListView.Contain)
      }
    } else if (activeTab === "search") {
      if (searchResults.length === 0) return
      cursorActive = true
      searchCursor = Math.max(0, Math.min(searchResults.length - 1, searchCursor + delta))
      if (panel.loadedContent && panel.loadedContent.searchListView) {
        panel.loadedContent.searchListView.positionViewAtIndex(searchCursor, ListView.Contain)
      }
    }
  }

  function activateListCursor() {
    if (activeTab === "queue" && cursorActive && queueCursor >= 0 && queueCursor < queueItems.length) {
      queueJump(queueItems[queueCursor].queueIndex)
      return true
    }
    if (activeTab === "search" && cursorActive && searchCursor >= 0 && searchCursor < searchResults.length) {
      var item = searchResults[searchCursor]
      playVideo(item.videoId, item.title)
      return true
    }
    return false
  }

  function reorderQueueCursor(delta) {
    if (activeTab !== "queue" || !cursorActive || queueItems.length < 2) return
    var next = queueCursor + delta
    if (next < 0 || next >= queueItems.length) return
    var fromQ = queueItems[queueCursor].queueIndex
    var toQ = queueItems[next].queueIndex
    queueCursor = next
    queueMove(fromQ, toQ)
  }

  function deleteQueueCursor() {
    if (activeTab !== "queue" || !cursorActive || queueCursor < 0 || queueCursor >= queueItems.length) return
    queueRemove(queueItems[queueCursor].queueIndex)
  }

  onOpenedChanged: {
    if (opened) {
      cursorActive = false
      requestSnapshot(true)
      if (!apiReachable && mprisPlayer && mprisPlayer.positionSupported) {
        livePosition = Number(mprisPlayer.position) || 0
      }
    }
  }

  Component.onCompleted: requestSnapshot(false)

  // ---------- Background processes ----------
  Process {
    id: snapshotProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applySnapshot(text)
    }
  }

  Process {
    id: actionProc
    property string feedbackOnSuccess: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        try {
          var data = JSON.parse(text || "{}")
          if (data && data.ok === false && data.error) {
            root.showFeedback(strings.t("feedback.error").arg(String(data.error)), true)
          } else {
            root.applySnapshot(text)
            if (actionProc.feedbackOnSuccess !== "") {
              root.showFeedback(actionProc.feedbackOnSuccess, false)
            }
          }
        } catch (e) {
          // Ignore malformed output.
        }
      }
    }
    onExited: {
      actionProc.feedbackOnSuccess = ""
      if (root.pendingActionArgs) {
        var nextCmd = root.pendingActionArgs
        var nextFb = root.pendingFeedback
        root.pendingActionArgs = null
        root.pendingFeedback = ""
        Qt.callLater(function() {
          actionProc.feedbackOnSuccess = nextFb
          actionProc.command = nextCmd
          actionProc.running = true
        })
      }
    }
  }

  Process {
    id: searchProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.searchLoading = false
        try {
          var parsed = JSON.parse(text || "{}")
          if (parsed && parsed.ok && parsed.data) {
            root.searchResults = Model.normalizeSearchResults(parsed.data)
            root.searchCursor = 0
          } else {
            root.searchResults = []
            if (parsed && parsed.error) {
              root.showFeedback(strings.t("feedback.error").arg(String(parsed.error)), true)
            }
          }
        } catch (e) {
          root.searchResults = []
        }
      }
    }
    onExited: root.searchLoading = false
  }

  Process {
    id: windowProc
    property string doneNotice: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.setupBusy = false
        root.applySnapshot(text)
        try {
          var parsed = JSON.parse(text || "{}")
          if (parsed && parsed.ok === false && parsed.error) {
            root.showFeedback(strings.t("feedback.error").arg(String(parsed.error)), true)
          } else if (windowProc.doneNotice !== "") {
            root.showFeedback(windowProc.doneNotice, false)
          }
        } catch (e) {}
      }
    }
    onExited: {
      root.setupBusy = false
      windowProc.doneNotice = ""
      Qt.callLater(function() { root.requestSnapshot(root.opened) })
    }
  }

  // ---------- Timers ----------
  Timer {
    id: pollTimer
    interval: root.opened ? 2000 : (root.pollIntervalSec * 1000)
    repeat: true
    running: root.opened || root.backgroundPollingEnabled
    onTriggered: root.requestSnapshot(root.opened)
  }

  Timer {
    id: positionTickTimer
    interval: 1000
    repeat: true
    running: root.opened && root.playing && root.hasProgress && !root.seeking
    onTriggered: {
      if (root.apiReachable) {
        root.livePosition = Math.min(root.trackLength, root.livePosition + 1)
      } else if (root.mprisPlayer && root.mprisPlayer.positionSupported) {
        root.livePosition = Number(root.mprisPlayer.position) || 0
      }
    }
  }

  Timer {
    id: feedbackClearTimer
    interval: 3200
    repeat: false
    onTriggered: root.feedbackText = ""
  }

  // ---------- Bar Widget ----------
  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.playing ? "󰎈" : (root.hasTrack ? "󰏤" : "󰝚")
    labelText: root.barTitleLabel
    active: root.opened
    opacity: root.playing ? 1.0 : (root.appRunning || root.hasTrack ? 0.72 : 0.48)
    tooltipText: Model.buildTooltip(
      root.effectiveSong,
      root.appRunning || !!root.mprisPlayer,
      function(k) { return strings.t(k) }
    )

    Behavior on opacity {
      NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic }
    }

    onPressed: function(b) {
      if (b === Qt.MiddleButton) root.togglePlayPause()
      else if (b === Qt.RightButton) {
        if (root.apiReachable) root.toggleMute()
        else root.nextTrack()
      } else {
        root.toggle()
      }
    }

    onWheelMoved: function(delta) {
      var wheel = Util.wheelSteps(root.wheelAccumulator, delta)
      root.wheelAccumulator = wheel.remainder
      if (wheel.steps === 0) return
      if (root.apiReachable) {
        root.setVolume(root.liveVolume + wheel.steps * 5)
      } else if (wheel.steps > 0) {
        root.previousTrack()
      } else {
        root.nextTrack()
      }
    }
  }

  // ---------- Popup Panel ----------
  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(580))

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias searchInput: searchField
      property alias queueListView: queueList
      property alias searchListView: searchList

      implicitHeight: mainColumn.implicitHeight
      anchors.fill: parent
      blocked: searchField.activeFocus
      reorderable: root.activeTab === "queue"

      onMoveRequested: function(dx, dy) {
        if (dy !== 0 && (root.activeTab === "queue" || root.activeTab === "search")) {
          root.moveListCursor(dy)
          return
        }
        if (dx !== 0 && root.activeTab === "player") {
          root.seekRelative(dx * 10)
        }
      }
      onReorderRequested: function(dy) { root.reorderQueueCursor(dy) }
      onDeleteRequested: root.deleteQueueCursor()
      onActivateRequested: {
        if (root.activateListCursor()) return
        if (root.activeTab === "player") root.togglePlayPause()
      }
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        if (t === "1") root.switchTab("player")
        else if (t === "2") root.switchTab("queue")
        else if (t === "3") root.switchTab("search")
        else if (t === "/") root.focusSearchInput()
        else if (root.activeTab !== "search") {
          if (t === "n" || t === "N") root.nextTrack()
          else if (t === "p" || t === "P") root.previousTrack()
          else if (t === "m" || t === "M") root.toggleMute()
          else if (t === "s" || t === "S") root.toggleShuffle()
          else if (t === "r" || t === "R") root.cycleRepeat()
        }
      }

      Column {
        id: mainColumn
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(10)

        // ---------- Top Bar: App title, status, window background toggle ----------
        Item {
          width: parent.width
          implicitHeight: Math.max(headerLeft.implicitHeight, windowBtn.implicitHeight)

          Row {
            id: headerLeft
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(0, parent.width - windowBtn.implicitWidth - Style.space(8))
            spacing: Style.space(6)
            clip: true

            Rectangle {
              id: statusDot
              width: Style.space(7)
              height: Style.space(7)
              radius: width / 2
              color: root.statusDotColor
              anchors.verticalCenter: parent.verticalCenter
            }

            PlainText {
              id: appTitleText
              text: strings.t("app.name")
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.subtitle
              font.bold: true
              anchors.verticalCenter: parent.verticalCenter
            }

            PlainText {
              text: "· " + root.statusBadgeText
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              width: Math.max(0, headerLeft.width - statusDot.width - appTitleText.implicitWidth - Style.space(12))
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          Button {
            id: windowBtn
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            iconText: !root.appRunning ? "󰐊" : (root.windowVisible ? "󰘔" : "󰏌")
            text: !root.appRunning
              ? strings.t("window.launch")
              : (root.windowVisible ? strings.t("window.hide") : strings.t("window.show"))
            tooltipText: !root.appRunning
              ? strings.t("window.launchTooltip")
              : (root.windowVisible ? strings.t("window.hideTooltip") : strings.t("window.showTooltip"))
            foreground: root.foreground
            accent: root.accentColor
            fontFamily: root.fontFamily
            fontSize: Style.font.caption
            iconSize: Style.font.iconSmall
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(4)
            bordered: true
            enabled: !root.setupBusy
            onClicked: {
              if (!root.appRunning) {
                root.runWindowCommand(["launch-background"])
              } else if (root.windowVisible) {
                root.runWindowCommand(["hide-window"])
              } else {
                root.runWindowCommand(["show-window"])
                root.close()
              }
            }
          }
        }

        // ---------- Tabs ----------
        ButtonGroup {
          id: tabGroup
          width: parent.width
          foreground: root.foreground
          accent: root.accentColor
          fontFamily: root.fontFamily
          fontSize: Style.font.bodySmall
          focusable: false
          value: root.activeTab
          options: [
            { value: "player", label: strings.t("tab.player"), icon: "󰎈" },
            { value: "queue", label: strings.t("tab.queue"), icon: "󰲸" },
            { value: "search", label: strings.t("tab.search"), icon: "󰍉" }
          ]
          onChanged: function(v) { root.switchTab(v) }
        }

        // ---------- Setup / Auth / Offline Banner (only shown when API isn't live) ----------
        BorderSurface {
          id: setupBanner
          width: parent.width
          visible: !root.apiReachable
          radius: Style.cornerRadius
          color: Style.normalFillFor(root.foreground, root.accentColor)
          borderSpec: Border.controlSpec("normal", root.foreground, root.accentColor)
          implicitHeight: visible ? bannerCol.implicitHeight + Style.space(18) : 0

          Column {
            id: bannerCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Style.space(10)
            spacing: Style.space(8)

            PlainText {
              width: parent.width
              text: !root.appRunning
                ? strings.t("setup.offlineTitle")
                : (root.authRequired ? strings.t("status.authRequired") : strings.t("setup.title"))
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              font.bold: true
              wrapMode: Text.WordWrap
            }

            PlainText {
              width: parent.width
              text: root.setupBusy
                ? strings.t("setup.busy")
                : (!root.appRunning
                  ? strings.t("setup.offlineBody")
                  : (root.authRequired ? strings.t("setup.authBody") : strings.t("setup.body")))
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              wrapMode: Text.WordWrap
            }

            Row {
              spacing: Style.space(6)
              visible: !root.setupBusy

              Button {
                visible: !root.appRunning && !root.configApiEnabled
                iconText: "󰒓"
                text: strings.t("setup.enableRestart")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                iconSize: Style.font.iconSmall
                bordered: true
                selected: true
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(5)
                onClicked: root.runWindowCommand(["setup-background", "--restart"])
              }

              Button {
                visible: !root.appRunning && root.configApiEnabled
                iconText: "󰐊"
                text: strings.t("window.launch")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                iconSize: Style.font.iconSmall
                bordered: true
                selected: true
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(5)
                onClicked: root.runWindowCommand(["launch-background"])
              }

              Button {
                visible: root.appRunning && root.authRequired
                iconText: "󰌋"
                text: strings.t("setup.authorize")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                iconSize: Style.font.iconSmall
                bordered: true
                selected: true
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(5)
                onClicked: root.runWindowCommand(["authorize"])
              }

              Button {
                visible: root.appRunning && !root.authRequired
                iconText: "󰑓"
                text: strings.t("setup.enableRestart")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                iconSize: Style.font.iconSmall
                bordered: true
                selected: true
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(5)
                onClicked: root.runWindowCommand(["setup-background", "--restart"])
              }

              Button {
                visible: root.appRunning && !root.authRequired && !root.configApiEnabled
                text: strings.t("setup.configureOnly")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                bordered: true
                horizontalPadding: Style.space(8)
                verticalPadding: Style.space(5)
                onClicked: root.runWindowCommand(["setup-background"], strings.t("setup.savedNoRestart"))
              }
            }
          }
        }

        // ==================== TAB 1: PLAYER ====================
        Column {
          id: playerTab
          width: parent.width
          visible: root.activeTab === "player"
          spacing: Style.space(10)

          // Hero: artwork + title/artist/album
          Row {
            width: parent.width
            spacing: Style.space(12)

            BorderSurface {
              id: artTile
              width: Style.space(root.artSize)
              height: Style.space(root.artSize)
              radius: Style.spacing.labelGap
              color: Style.normalFillFor(root.foreground, root.accentColor)
              borderSpec: Border.controlSpec("normal", root.foreground, root.accentColor)

              Image {
                id: heroArt
                anchors.fill: parent
                anchors.margins: Style.space(2)
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                cache: true
                source: root.effectiveSong ? root.effectiveSong.artUrl : ""
                visible: status === Image.Ready
                sourceSize.width: Math.max(1, Math.round(width * Screen.devicePixelRatio))
                sourceSize.height: Math.max(1, Math.round(height * Screen.devicePixelRatio))
              }

              PlainText {
                anchors.centerIn: parent
                visible: heroArt.status !== Image.Ready
                text: heroArt.status === Image.Loading ? "󰧑" : "󰝚"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.display
              }
            }

            Column {
              width: parent.width - artTile.width - Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(3)

              PlainText {
                width: parent.width
                text: root.hasTrack ? root.effectiveSong.title : strings.t("player.nothingPlaying")
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
                font.bold: true
                elide: Text.ElideRight
                maximumLineCount: 2
                wrapMode: Text.WordWrap
              }

              PlainText {
                width: parent.width
                text: root.hasTrack ? root.effectiveSong.artist : strings.t("player.noTrackHint")
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.bodySmall
                elide: Text.ElideRight
                maximumLineCount: root.hasTrack ? 1 : 2
                wrapMode: root.hasTrack ? Text.NoWrap : Text.WordWrap
                visible: text !== ""
              }

              PlainText {
                width: parent.width
                text: root.hasTrack ? root.effectiveSong.album : ""
                color: root.subtle
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
                visible: text !== ""
              }
            }
          }

          // Seek slider + timestamps + -10s / +10s
          Column {
            width: parent.width
            spacing: Style.space(2)
            visible: root.hasProgress

            Row {
              width: parent.width
              spacing: Style.space(4)

              Button {
                id: seekBackBtn
                anchors.verticalCenter: parent.verticalCenter
                text: "-10"
                tooltipText: strings.t("player.seekBack").arg(Commons.I18n.formatNumber(10))
                foreground: root.dim
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                horizontalPadding: Style.space(5)
                verticalPadding: Style.space(3)
                enabled: root.canSeek
                opacity: enabled ? 1.0 : 0.4
                onClicked: root.seekRelative(-10)
              }

              PanelSlider {
                id: seekBar
                width: Math.max(Style.space(80), parent.width - seekBackBtn.implicitWidth - seekFwdBtn.implicitWidth - Style.space(8))
                anchors.verticalCenter: parent.verticalCenter
                bar: root.bar
                minimum: 0
                maximum: Math.max(1, root.trackLength)
                step: Math.max(1, Math.round(root.trackLength / 60))
                value: root.livePosition
                fillColor: root.accentColor
                enabled: root.canSeek
                onDraggingChanged: root.seeking = dragging
                onMoved: function(v) { root.livePosition = v }
                onReleased: function(v) { root.seekTo(v) }
              }

              Button {
                id: seekFwdBtn
                anchors.verticalCenter: parent.verticalCenter
                text: "+10"
                tooltipText: strings.t("player.seekForward").arg(Commons.I18n.formatNumber(10))
                foreground: root.dim
                accent: root.accentColor
                fontFamily: root.fontFamily
                fontSize: Style.font.caption
                horizontalPadding: Style.space(5)
                verticalPadding: Style.space(3)
                enabled: root.canSeek
                opacity: enabled ? 1.0 : 0.4
                onClicked: root.seekRelative(10)
              }
            }

            Item {
              width: parent.width
              implicitHeight: elapsedText.implicitHeight

              PlainText {
                id: elapsedText
                anchors.left: parent.left
                text: Model.formatTime(root.livePosition)
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              PlainText {
                anchors.right: parent.right
                text: Model.formatTime(root.trackLength)
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }

          // Primary Transport Row: Dislike · Shuffle · Prev · Play/Pause · Next · Repeat · Like
          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: Style.space(4)

            Button {
              iconText: "󰔑"
              tooltipText: root.likeState === "DISLIKE" ? strings.t("player.disliked") : strings.t("player.dislike")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              selected: root.apiReachable && root.likeState === "DISLIKE"
              horizontalPadding: Style.space(7)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable && root.hasTrack
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.toggleDislike()
            }

            Button {
              iconText: "󰒝"
              tooltipText: root.shuffle ? strings.t("player.shuffleOn") : strings.t("player.shuffleOff")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              selected: root.apiReachable ? root.shuffle : !!(root.mprisPlayer && root.mprisPlayer.shuffle)
              horizontalPadding: Style.space(7)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable || !!(root.mprisPlayer && root.mprisPlayer.shuffleSupported)
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.toggleShuffle()
            }

            Button {
              iconText: Commons.I18n.rightToLeft ? "󰒭" : "󰒮"
              tooltipText: strings.t("player.previous")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable || !!(root.mprisPlayer && root.mprisPlayer.canGoPrevious)
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.previousTrack()
            }

            Button {
              iconText: root.playing ? "󰏤" : "󰐊"
              tooltipText: root.playing ? strings.t("player.pause") : strings.t("player.play")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              iconSize: Style.font.iconLarge
              bordered: true
              horizontalPadding: Style.space(14)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable || !!root.mprisPlayer
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.togglePlayPause()
            }

            Button {
              iconText: Commons.I18n.rightToLeft ? "󰒮" : "󰒭"
              tooltipText: strings.t("player.next")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable || !!(root.mprisPlayer && root.mprisPlayer.canGoNext)
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.nextTrack()
            }

            Button {
              iconText: Model.repeatGlyph(root.repeatMode)
              tooltipText: strings.t(Model.repeatLabelKey(root.repeatMode))
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              selected: root.apiReachable
                ? root.repeatMode !== "NONE"
                : !!(root.mprisPlayer && root.mprisPlayer.loopState !== MprisLoopState.None)
              horizontalPadding: Style.space(7)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable || !!(root.mprisPlayer && root.mprisPlayer.loopSupported)
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.cycleRepeat()
            }

            Button {
              iconText: "󰔓"
              tooltipText: root.likeState === "LIKE" ? strings.t("player.liked") : strings.t("player.like")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              selected: root.apiReachable && root.likeState === "LIKE"
              horizontalPadding: Style.space(7)
              verticalPadding: Style.space(6)
              enabled: root.apiReachable && root.hasTrack
              opacity: enabled ? 1.0 : 0.35
              onClicked: root.toggleLike()
            }
          }

          // YouTube Music internal Volume slider
          Row {
            width: parent.width
            spacing: Style.space(6)
            visible: root.apiReachable

            Button {
              id: muteBtn
              anchors.verticalCenter: parent.verticalCenter
              iconText: Model.volumeGlyph(root.liveVolume, root.apiMuted)
              tooltipText: root.apiMuted ? strings.t("player.unmute") : strings.t("player.mute")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              selected: root.apiMuted
              horizontalPadding: Style.space(6)
              verticalPadding: Style.space(4)
              onClicked: root.toggleMute()
            }

            PanelSlider {
              id: volumeSlider
              width: parent.width - muteBtn.implicitWidth - volumePct.width - Style.space(12)
              anchors.verticalCenter: parent.verticalCenter
              bar: root.bar
              minimum: 0
              maximum: 100
              step: 5
              integer: true
              value: root.apiMuted ? 0 : root.liveVolume
              fillColor: root.apiMuted ? root.dim : root.accentColor
              onDraggingChanged: root.draggingVolume = dragging
              onMoved: function(v) { root.liveVolume = Math.round(v) }
              onReleased: function(v) { root.setVolume(v) }
              onRightClicked: root.toggleMute()
            }

            PlainText {
              id: volumePct
              width: Style.space(36)
              anchors.verticalCenter: parent.verticalCenter
              horizontalAlignment: Text.AlignRight
              text: strings.t("player.volumePercent").arg(Commons.I18n.formatNumber(root.apiMuted ? 0 : root.liveVolume))
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          // Up Next mini-preview
          Column {
            width: parent.width
            spacing: Style.space(6)
            visible: root.apiReachable && root.upNextItem !== null

            PanelSeparator {
              width: parent.width
              foreground: root.foreground
            }

            PanelSectionHeader {
              text: strings.t("player.upNext")
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            CursorSurface {
              width: parent.width
              implicitHeight: upNextRow.implicitHeight + Style.space(10)
              bordered: true
              foreground: root.foreground
              accent: root.accentColor

              Row {
                id: upNextRow
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(8)
                spacing: Style.space(8)

                PlainText {
                  anchors.verticalCenter: parent.verticalCenter
                  text: "󰒭"
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                }

                Column {
                  width: parent.width - upNextPlayBtn.implicitWidth - Style.space(32)
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(1)

                  PlainText {
                    width: parent.width
                    text: root.upNextItem ? root.upNextItem.title : ""
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    elide: Text.ElideRight
                  }

                  PlainText {
                    width: parent.width
                    text: root.upNextItem ? root.upNextItem.artist : ""
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                    visible: text !== ""
                  }
                }

                Button {
                  id: upNextPlayBtn
                  anchors.verticalCenter: parent.verticalCenter
                  iconText: "󰐊"
                  tooltipText: strings.t("player.playNow")
                  foreground: root.foreground
                  accent: root.accentColor
                  fontFamily: root.fontFamily
                  iconSize: Style.font.iconSmall
                  horizontalPadding: Style.space(6)
                  verticalPadding: Style.space(4)
                  onClicked: if (root.upNextItem) root.queueJump(root.upNextItem.queueIndex)
                }
              }

              MouseArea {
                anchors.fill: parent
                z: -1
                cursorShape: Qt.PointingHandCursor
                onClicked: root.switchTab("queue")
              }
            }
          }
        }

        // ==================== TAB 2: QUEUE ====================
        Column {
          id: queueTab
          width: parent.width
          visible: root.activeTab === "queue"
          spacing: Style.space(8)

          Item {
            width: parent.width
            implicitHeight: Math.max(queueHdrRow.implicitHeight, queueActionsRow.implicitHeight)

            Row {
              id: queueHdrRow
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              PanelSectionHeader {
                text: strings.t("queue.header")
                foreground: root.foreground
                fontFamily: root.fontFamily
                anchors.verticalCenter: parent.verticalCenter
              }

              PlainText {
                visible: root.apiReachable && root.queueItems.length > 0
                text: "(" + strings.tn("queue.count", root.queueItems.length).arg(Commons.I18n.formatNumber(root.queueItems.length)) + ")"
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                anchors.verticalCenter: parent.verticalCenter
              }
            }

            Row {
              id: queueActionsRow
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(4)
              visible: root.apiReachable

              Button {
                iconText: "󰑐"
                tooltipText: strings.t("queue.refresh")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                iconSize: Style.font.iconSmall
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(4)
                onClicked: root.requestSnapshot(true)
              }

              Button {
                iconText: "󰩺"
                tooltipText: strings.t("queue.clear")
                foreground: root.foreground
                accent: root.accentColor
                fontFamily: root.fontFamily
                iconSize: Style.font.iconSmall
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(4)
                enabled: root.queueItems.length > 0
                opacity: enabled ? 1.0 : 0.35
                onClicked: root.queueClear()
              }
            }
          }

          PlainText {
            width: parent.width
            visible: !root.apiReachable
            text: strings.t("queue.needsApi")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          PlainText {
            width: parent.width
            visible: root.apiReachable && root.queueItems.length === 0
            text: strings.t("queue.empty")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          ListView {
            id: queueList
            width: parent.width
            visible: root.apiReachable && root.queueItems.length > 0
            height: visible ? Math.min(Style.space(320), Math.max(Style.space(52), contentHeight)) : 0
            clip: true
            spacing: Style.space(3)
            model: root.queueItems
            boundsBehavior: Flickable.StopAtBounds

            ScrollBar.vertical: ScrollBar {
              policy: queueList.contentHeight > queueList.height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
            }

            delegate: CursorSurface {
              id: qRow
              required property var modelData
              required property int index

              width: queueList.width
              implicitHeight: Style.space(44)
              hasCursor: root.cursorActive && root.activeTab === "queue" && root.queueCursor === index
              current: modelData.selected === true
              foreground: root.foreground
              accent: root.accentColor

              MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onEntered: {
                  root.cursorActive = true
                  root.queueCursor = qRow.index
                }
                onClicked: root.queueJump(qRow.modelData.queueIndex)
              }

              Row {
                anchors.fill: parent
                anchors.leftMargin: Style.space(6)
                anchors.rightMargin: Style.space(6)
                spacing: Style.space(8)

                BorderSurface {
                  width: Style.space(32)
                  height: Style.space(32)
                  anchors.verticalCenter: parent.verticalCenter
                  radius: Style.space(3)
                  color: Style.normalFillFor(root.foreground, root.accentColor)
                  borderSpec: Border.controlSpec("normal", root.foreground, root.accentColor)

                  Image {
                    anchors.fill: parent
                    anchors.margins: 1
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    cache: true
                    source: qRow.modelData.artUrl
                    visible: status === Image.Ready
                    sourceSize.width: Math.max(1, Math.round(width * Screen.devicePixelRatio))
                    sourceSize.height: Math.max(1, Math.round(height * Screen.devicePixelRatio))
                  }

                  PlainText {
                    anchors.centerIn: parent
                    visible: qRow.modelData.artUrl === ""
                    text: qRow.modelData.selected ? "󰎈" : "󰝚"
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                  }
                }

                Column {
                  width: Math.max(0, parent.width - Style.space(32) - qRowControls.width - Style.space(16))
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(1)

                  PlainText {
                    width: parent.width
                    text: qRow.modelData.title
                    color: qRow.modelData.selected ? root.accentColor : root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: qRow.modelData.selected
                    elide: Text.ElideRight
                  }

                  PlainText {
                    width: parent.width
                    text: qRow.modelData.artist !== ""
                      ? (qRow.modelData.durationText !== "" ? qRow.modelData.artist + " · " + qRow.modelData.durationText : qRow.modelData.artist)
                      : qRow.modelData.durationText
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                    visible: text !== ""
                  }
                }

                Row {
                  id: qRowControls
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(2)

                  Button {
                    visible: qRow.hasCursor && qRow.index > 0
                    iconText: "󰁝"
                    tooltipText: strings.t("queue.moveUp")
                    foreground: root.foreground
                    accent: root.accentColor
                    fontFamily: root.fontFamily
                    iconSize: Style.font.iconSmall
                    horizontalPadding: Style.space(4)
                    verticalPadding: Style.space(4)
                    onClicked: {
                      var targetQ = root.queueItems[qRow.index - 1].queueIndex
                      root.queueMove(qRow.modelData.queueIndex, targetQ)
                    }
                  }

                  Button {
                    visible: qRow.hasCursor && qRow.index < root.queueItems.length - 1
                    iconText: "󰁅"
                    tooltipText: strings.t("queue.moveDown")
                    foreground: root.foreground
                    accent: root.accentColor
                    fontFamily: root.fontFamily
                    iconSize: Style.font.iconSmall
                    horizontalPadding: Style.space(4)
                    verticalPadding: Style.space(4)
                    onClicked: {
                      var targetQ = root.queueItems[qRow.index + 1].queueIndex
                      root.queueMove(qRow.modelData.queueIndex, targetQ)
                    }
                  }

                  Button {
                    visible: qRow.hasCursor
                    iconText: "󰅖"
                    tooltipText: strings.t("queue.remove")
                    foreground: root.foreground
                    accent: root.accentColor
                    fontFamily: root.fontFamily
                    iconSize: Style.font.iconSmall
                    horizontalPadding: Style.space(4)
                    verticalPadding: Style.space(4)
                    onClicked: root.queueRemove(qRow.modelData.queueIndex)
                  }

                  PlainText {
                    visible: !qRow.hasCursor && qRow.modelData.selected
                    anchors.verticalCenter: parent.verticalCenter
                    text: "󰎈"
                    color: root.accentColor
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                  }
                }
              }
            }
          }
        }

        // ==================== TAB 3: SEARCH ====================
        Column {
          id: searchTab
          width: parent.width
          visible: root.activeTab === "search"
          spacing: Style.space(8)

          Row {
            width: parent.width
            spacing: Style.space(6)

            TextField {
              id: searchField
              width: parent.width - searchBtn.implicitWidth - Style.space(6)
              placeholderText: strings.t("search.placeholder")
              foreground: root.foreground
              accent: root.accentColor
              font.family: root.fontFamily
              font.pixelSize: Style.font.bodySmall
              enabled: root.apiReachable
              Keys.priority: Keys.BeforeItem
              Keys.onReturnPressed: function(event) {
                event.accepted = true
                root.performSearch(text)
              }
              Keys.onEnterPressed: function(event) {
                event.accepted = true
                root.performSearch(text)
              }
              Keys.onDownPressed: function(event) {
                if (root.searchResults.length > 0) {
                  event.accepted = true
                  root.cursorActive = true
                  root.searchCursor = 0
                  Qt.callLater(function() { keyCatcher.forceActiveFocus() })
                }
              }
              Keys.onEscapePressed: function(event) {
                event.accepted = true
                if (text !== "") text = ""
                else root.close()
              }
              onVisibleChanged: {
                if (visible && root.opened && root.activeTab === "search") {
                  Qt.callLater(function() {
                    if (root.opened && root.activeTab === "search") searchField.forceActiveFocus()
                  })
                }
              }
            }

            Button {
              id: searchBtn
              anchors.verticalCenter: parent.verticalCenter
              iconText: "󰍉"
              tooltipText: strings.t("search.submit")
              foreground: root.foreground
              accent: root.accentColor
              fontFamily: root.fontFamily
              bordered: true
              iconSpinning: root.searchLoading
              enabled: root.apiReachable && searchField.text.trim() !== ""
              opacity: enabled ? 1.0 : 0.4
              onClicked: root.performSearch(searchField.text)
            }
          }

          PlainText {
            width: parent.width
            visible: !root.apiReachable
            text: strings.t("search.needsApi")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          PlainText {
            width: parent.width
            visible: root.apiReachable && root.searchLoading
            text: strings.t("search.searching")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
          }

          PlainText {
            width: parent.width
            visible: root.apiReachable && !root.searchLoading && root.searchResults.length === 0
            text: root.searchAttempted ? strings.t("search.noResults") : strings.t("search.empty")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          PlainText {
            width: parent.width
            visible: root.apiReachable && !root.searchLoading && root.searchResults.length > 0
            text: strings.tn("search.resultsCount", root.searchResults.length).arg(Commons.I18n.formatNumber(root.searchResults.length))
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          ListView {
            id: searchList
            width: parent.width
            visible: root.apiReachable && !root.searchLoading && root.searchResults.length > 0
            height: visible ? Math.min(Style.space(290), Math.max(Style.space(52), contentHeight)) : 0
            clip: true
            spacing: Style.space(3)
            model: root.searchResults
            boundsBehavior: Flickable.StopAtBounds

            ScrollBar.vertical: ScrollBar {
              policy: searchList.contentHeight > searchList.height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
            }

            delegate: CursorSurface {
              id: sRow
              required property var modelData
              required property int index

              width: searchList.width
              implicitHeight: Style.space(48)
              hasCursor: root.cursorActive && root.activeTab === "search" && root.searchCursor === index
              foreground: root.foreground
              accent: root.accentColor

              MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onEntered: {
                  root.cursorActive = true
                  root.searchCursor = sRow.index
                }
                onClicked: root.playVideo(sRow.modelData.videoId, sRow.modelData.title)
              }

              Row {
                anchors.fill: parent
                anchors.leftMargin: Style.space(6)
                anchors.rightMargin: Style.space(6)
                spacing: Style.space(8)

                BorderSurface {
                  width: Style.space(36)
                  height: Style.space(36)
                  anchors.verticalCenter: parent.verticalCenter
                  radius: Style.space(3)
                  color: Style.normalFillFor(root.foreground, root.accentColor)
                  borderSpec: Border.controlSpec("normal", root.foreground, root.accentColor)

                  Image {
                    anchors.fill: parent
                    anchors.margins: 1
                    fillMode: Image.PreserveAspectCrop
                    asynchronous: true
                    cache: true
                    source: sRow.modelData.artUrl
                    visible: status === Image.Ready
                    sourceSize.width: Math.max(1, Math.round(width * Screen.devicePixelRatio))
                    sourceSize.height: Math.max(1, Math.round(height * Screen.devicePixelRatio))
                  }

                  PlainText {
                    anchors.centerIn: parent
                    visible: sRow.modelData.artUrl === ""
                    text: "󰝚"
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                  }
                }

                Column {
                  width: Math.max(0, parent.width - Style.space(36) - sRowActions.width - Style.space(16))
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(1)

                  PlainText {
                    width: parent.width
                    text: sRow.modelData.title
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    elide: Text.ElideRight
                  }

                  PlainText {
                    width: parent.width
                    text: sRow.modelData.subtitle
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                    visible: text !== ""
                  }
                }

                Row {
                  id: sRowActions
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(2)

                  Button {
                    iconText: "󰐊"
                    tooltipText: strings.t("search.playNow")
                    foreground: root.foreground
                    accent: root.accentColor
                    fontFamily: root.fontFamily
                    iconSize: Style.font.iconSmall
                    horizontalPadding: Style.space(5)
                    verticalPadding: Style.space(4)
                    onClicked: root.playVideo(sRow.modelData.videoId, sRow.modelData.title)
                  }

                  Button {
                    iconText: "󰐑"
                    tooltipText: strings.t("search.playNext")
                    foreground: root.foreground
                    accent: root.accentColor
                    fontFamily: root.fontFamily
                    iconSize: Style.font.iconSmall
                    horizontalPadding: Style.space(5)
                    verticalPadding: Style.space(4)
                    onClicked: root.queueAdd(sRow.modelData.videoId, "INSERT_AFTER_CURRENT_VIDEO", sRow.modelData.title)
                  }

                  Button {
                    iconText: "󰐕"
                    tooltipText: strings.t("search.addEnd")
                    foreground: root.foreground
                    accent: root.accentColor
                    fontFamily: root.fontFamily
                    iconSize: Style.font.iconSmall
                    horizontalPadding: Style.space(5)
                    verticalPadding: Style.space(4)
                    onClicked: root.queueAdd(sRow.modelData.videoId, "INSERT_AT_END", sRow.modelData.title)
                  }
                }
              }
            }
          }
        }

        // ---------- Transient Feedback Strip ----------
        BorderSurface {
          width: parent.width
          visible: root.feedbackText !== ""
          opacity: visible ? 1 : 0
          radius: Style.cornerRadius
          color: Style.selectedFillFor(root.foreground, root.feedbackIsError ? Commons.Color.urgent : root.accentColor)
          borderSpec: Border.controlSpec("normal", root.foreground, root.feedbackIsError ? Commons.Color.urgent : root.accentColor)
          implicitHeight: visible ? feedbackLabel.implicitHeight + Style.space(10) : 0

          Behavior on opacity {
            NumberAnimation { duration: Style.duration(root.feedbackText !== "" ? 180 : 120); easing.type: Easing.OutCubic }
          }

          PlainText {
            id: feedbackLabel
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.margins: Style.space(8)
            text: root.feedbackText
            color: root.feedbackIsError ? Commons.Color.urgent : root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }
        }
      }
    }
  }
}
