var MAX_STRING_LEN = 160
var MAX_TOOLTIP_LEN = 220
var MAX_BAR_TITLE_LEN = 28
var MAX_QUEUE_ITEMS = 100
var MAX_SEARCH_ITEMS = 30
var MAX_URL_LEN = 512
var MAX_DURATION_SECONDS = 86400

var VIDEO_ID_RE = /^[A-Za-z0-9_-]{6,32}$/
var PLAYLIST_ID_RE = /^[A-Za-z0-9_-]{2,128}$/
var ALLOWED_ART_HOSTS = [
  "ytimg.com",
  "googleusercontent.com",
  "ggpht.com",
  "youtube.com"
]

var NAMED_ENTITIES = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: "\"",
  apos: "'",
  nbsp: " "
}

function clampNumber(value, min, max, fallback) {
  var n = Number(value)
  if (!isFinite(n)) return fallback
  if (n < min) return min
  if (n > max) return max
  return n
}

function clampPort(value) {
  var n = Math.round(clampNumber(value, 1024, 65535, 26538))
  return n
}

function stripControlChars(value) {
  return String(value === undefined || value === null ? "" : value)
    .replace(/[\u0000-\u001f\u007f-\u009f]/g, " ")
    .replace(/\s+/g, " ")
    .trim()
}

function sanitizeText(value, maxLen) {
  var limit = maxLen && maxLen > 0 ? maxLen : MAX_STRING_LEN
  var clean = stripControlChars(value)
  if (clean.length > limit) return clean.slice(0, Math.max(1, limit - 1)).trim() + "…"
  return clean
}

function decodeEntitiesOnce(text) {
  return String(text || "")
    .replace(/&#(\d{1,7});/g, function(whole, num) {
      var code = parseInt(num, 10)
      if (code >= 32 && code < 0x110000) return String.fromCodePoint(code)
      return " "
    })
    .replace(/&#x([0-9a-fA-F]{1,6});/g, function(whole, hex) {
      var code = parseInt(hex, 16)
      if (code >= 32 && code < 0x110000) return String.fromCodePoint(code)
      return " "
    })
    .replace(/&([a-zA-Z]+);/g, function(whole, name) {
      var hit = NAMED_ENTITIES[String(name).toLowerCase()]
      return hit === undefined ? whole : hit
    })
}

// Neutralizes markup-shaped input before passing dynamic strings into any
// Omarchy-owned component whose Text.textFormat the plugin cannot control
// (such as shared tooltips or notifications). Iteratively decodes entities
// so double-encoded payloads cannot reopen tags downstream.
function neutralizeMarkup(value, maxLen) {
  var limit = maxLen && maxLen > 0 ? maxLen : MAX_TOOLTIP_LEN
  var s = String(value === undefined || value === null ? "" : value).slice(0, limit * 4)
  for (var i = 0; i < 3; i++) {
    var decoded = decodeEntitiesOnce(s)
    if (decoded === s) break
    s = decoded
  }
  // Remove angle brackets and entity openers completely so neither Qt AutoText
  // nor Omarchy's notification Markup renderer can interpret tags or entities.
  s = s
    .replace(/<[^>]*>/g, " ")
    .replace(/[<>]/g, "")
    .replace(/&(?:#\d+|#x[0-9a-fA-F]+|[a-zA-Z]+);?/g, " ")
  return sanitizeText(s, limit)
}

function sanitizeVideoId(value) {
  var s = String(value || "").trim()
  return VIDEO_ID_RE.test(s) ? s : ""
}

function sanitizePlaylistId(value) {
  var s = String(value || "").trim()
  return PLAYLIST_ID_RE.test(s) ? s : ""
}

function isAllowedArtHost(hostname) {
  var host = String(hostname || "").toLowerCase().replace(/\.$/, "")
  if (!host) return false
  for (var i = 0; i < ALLOWED_ART_HOSTS.length; i++) {
    var allowed = ALLOWED_ART_HOSTS[i]
    if (host === allowed || host.endsWith("." + allowed)) return true
  }
  return false
}

function sanitizeArtUrl(value) {
  var raw = String(value || "").trim()
  if (!raw || raw.length > MAX_URL_LEN) return ""
  if (/[\u0000-\u001f\u007f\s<>"]/.test(raw)) return ""

  // Allow local Chromium MPRIS cover cache for fallback playback metadata.
  if (raw.indexOf("file:///tmp/.org.chromium.Chromium.") === 0) {
    if (raw.indexOf("..") >= 0 || raw.indexOf("?") >= 0 || raw.indexOf("#") >= 0) return ""
    return /^file:\/\/\/tmp\/\.org\.chromium\.Chromium\.[A-Za-z0-9._-]+$/.test(raw) ? raw : ""
  }

  var match = raw.match(/^https:\/\/([A-Za-z0-9.-]+)(?::443)?(\/[^\s<>"]*)$/)
  if (!match) return ""
  if (!isAllowedArtHost(match[1])) return ""
  return raw
}

function formatTime(seconds) {
  var total = Math.floor(clampNumber(seconds, 0, MAX_DURATION_SECONDS, 0))
  var h = Math.floor(total / 3600)
  var m = Math.floor((total % 3600) / 60)
  var s = total % 60
  var ss = s < 10 ? "0" + s : String(s)
  if (h > 0) {
    var mm = m < 10 ? "0" + m : String(m)
    return h + ":" + mm + ":" + ss
  }
  return m + ":" + ss
}

function joinRuns(obj) {
  if (!obj) return ""
  if (typeof obj === "string") return obj
  if (typeof obj.simpleText === "string") return obj.simpleText
  if (!Array.isArray(obj.runs)) return ""
  var parts = []
  for (var i = 0; i < obj.runs.length && i < 20; i++) {
    var run = obj.runs[i]
    if (run && typeof run.text === "string") parts.push(run.text)
  }
  return parts.join("")
}

function bestThumbnailUrl(thumbContainer) {
  var list = null
  if (thumbContainer && Array.isArray(thumbContainer.thumbnails)) list = thumbContainer.thumbnails
  else if (thumbContainer && thumbContainer.musicThumbnailRenderer && thumbContainer.musicThumbnailRenderer.thumbnail
    && Array.isArray(thumbContainer.musicThumbnailRenderer.thumbnail.thumbnails)) {
    list = thumbContainer.musicThumbnailRenderer.thumbnail.thumbnails
  }
  if (!list || list.length === 0) return ""
  var best = ""
  var bestScore = -1
  for (var i = 0; i < list.length && i < 12; i++) {
    var entry = list[i]
    if (!entry || typeof entry.url !== "string") continue
    var safe = sanitizeArtUrl(entry.url)
    if (!safe) continue
    var w = Number(entry.width) || 0
    // Prefer crisp ~180-360px thumbs over huge originals or tiny 60px thumbs.
    var score = w >= 120 && w <= 544 ? 1000 + w : w
    if (score > bestScore) {
      bestScore = score
      best = safe
    }
  }
  return best
}

function normalizeLikeState(raw) {
  var state = raw && typeof raw === "object" ? raw.state : raw
  var upper = String(state || "").toUpperCase()
  if (upper === "LIKE" || upper === "DISLIKE" || upper === "INDIFFERENT") return upper
  return "INDIFFERENT"
}

function normalizeRepeatMode(raw) {
  var mode = raw && typeof raw === "object" ? raw.mode : raw
  var upper = String(mode || "").toUpperCase()
  if (upper === "ONE" || upper === "ALL" || upper === "NONE") return upper
  return "NONE"
}

function normalizeVolume(raw) {
  if (!raw || typeof raw !== "object") return { volume: 100, muted: false }
  return {
    volume: Math.round(clampNumber(raw.state !== undefined ? raw.state : raw.volume, 0, 100, 100)),
    muted: !!(raw.isMuted !== undefined ? raw.isMuted : raw.muted)
  }
}

function normalizeSong(raw) {
  if (!raw || typeof raw !== "object") {
    return {
      hasTrack: false,
      title: "",
      artist: "",
      album: "",
      duration: 0,
      elapsed: 0,
      isPaused: true,
      videoId: "",
      playlistId: "",
      artUrl: ""
    }
  }
  var title = sanitizeText(raw.title, MAX_STRING_LEN)
  var artist = sanitizeText(raw.artist, MAX_STRING_LEN)
  var album = sanitizeText(raw.album, MAX_STRING_LEN)
  var duration = clampNumber(raw.songDuration !== undefined ? raw.songDuration : raw.duration, 0, MAX_DURATION_SECONDS, 0)
  var elapsed = clampNumber(raw.elapsedSeconds !== undefined ? raw.elapsedSeconds : raw.elapsed, 0, Math.max(duration, MAX_DURATION_SECONDS), 0)
  if (duration > 0 && elapsed > duration) elapsed = duration
  var videoId = sanitizeVideoId(raw.videoId)
  var playlistId = sanitizePlaylistId(raw.playlistId)
  var artUrl = sanitizeArtUrl(raw.imageSrc || raw.artUrl || "")
  var hasTrack = title !== "" || artist !== "" || videoId !== ""
  return {
    hasTrack: hasTrack,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    elapsed: elapsed,
    isPaused: raw.isPaused === undefined ? true : !!raw.isPaused,
    videoId: videoId,
    playlistId: playlistId,
    artUrl: artUrl
  }
}

function unwrapQueueRenderer(item) {
  if (!item || typeof item !== "object") return null
  if (item.playlistPanelVideoRenderer) return item.playlistPanelVideoRenderer
  if (item.playlistPanelVideoWrapperRenderer
      && item.playlistPanelVideoWrapperRenderer.primaryRenderer
      && item.playlistPanelVideoWrapperRenderer.primaryRenderer.playlistPanelVideoRenderer) {
    return item.playlistPanelVideoWrapperRenderer.primaryRenderer.playlistPanelVideoRenderer
  }
  return null
}

function normalizeQueue(raw) {
  var empty = { items: [], currentIndex: -1, autoPlaying: false }
  if (!raw || typeof raw !== "object" || !Array.isArray(raw.items)) return empty
  var out = []
  var currentIndex = -1
  var limit = Math.min(raw.items.length, MAX_QUEUE_ITEMS)
  for (var i = 0; i < limit; i++) {
    var renderer = unwrapQueueRenderer(raw.items[i])
    if (!renderer) continue
    var videoId = sanitizeVideoId(renderer.videoId)
    var title = sanitizeText(joinRuns(renderer.title), MAX_STRING_LEN)
    if (!title && !videoId) continue
    var artistRaw = joinRuns(renderer.shortBylineText) || joinRuns(renderer.longBylineText)
    var artist = sanitizeText(artistRaw, MAX_STRING_LEN)
    var durationText = sanitizeText(joinRuns(renderer.lengthText), 24)
    var selected = renderer.selected === true
    if (selected && currentIndex < 0) currentIndex = out.length
    out.push({
      queueIndex: i,
      videoId: videoId,
      title: title || videoId,
      artist: artist,
      durationText: durationText,
      artUrl: bestThumbnailUrl(renderer.thumbnail),
      selected: selected
    })
  }
  return {
    items: out,
    currentIndex: currentIndex,
    autoPlaying: !!raw.autoPlaying
  }
}

function extractWatchVideoId(node, depth) {
  if (!node || typeof node !== "object" || depth > 7) return ""
  if (node.playlistItemData && node.playlistItemData.videoId) {
    var direct = sanitizeVideoId(node.playlistItemData.videoId)
    if (direct) return direct
  }
  if (node.watchEndpoint && node.watchEndpoint.videoId) {
    var ep = sanitizeVideoId(node.watchEndpoint.videoId)
    if (ep) return ep
  }
  if (node.playNavigationEndpoint && node.playNavigationEndpoint.watchEndpoint) {
    var playId = sanitizeVideoId(node.playNavigationEndpoint.watchEndpoint.videoId)
    if (playId) return playId
  }
  if (Array.isArray(node)) {
    for (var i = 0; i < node.length && i < 16; i++) {
      var found = extractWatchVideoId(node[i], depth + 1)
      if (found) return found
    }
    return ""
  }
  var keys = ["overlay", "content", "musicItemThumbnailOverlayRenderer", "musicPlayButtonRenderer",
    "navigationEndpoint", "onTap", "title", "runs", "flexColumns", "musicResponsiveListItemFlexColumnRenderer",
    "text", "buttons", "buttonRenderer", "menu"]
  for (var k = 0; k < keys.length; k++) {
    if (node[keys[k]]) {
      var hit = extractWatchVideoId(node[keys[k]], depth + 1)
      if (hit) return hit
    }
  }
  return ""
}

function extractDurationFromSubtitle(text) {
  var s = String(text || "")
  var match = s.match(/(?:^|[•·\-|]\s*)(\d{1,2}:\d{2}(?::\d{2})?)\s*$/)
  return match ? match[1] : ""
}

function normalizeResponsiveItem(renderer, sectionLabel) {
  if (!renderer || typeof renderer !== "object") return null
  var videoId = extractWatchVideoId(renderer, 0)
  if (!videoId) return null
  var cols = Array.isArray(renderer.flexColumns) ? renderer.flexColumns : []
  var title = ""
  var subtitleParts = []
  for (var i = 0; i < cols.length && i < 4; i++) {
    var col = cols[i] && cols[i].musicResponsiveListItemFlexColumnRenderer
    if (!col) continue
    var txt = sanitizeText(joinRuns(col.text), MAX_STRING_LEN)
    if (!txt) continue
    if (i === 0) title = txt
    else subtitleParts.push(txt)
  }
  if (!title) return null
  var subtitle = sanitizeText(subtitleParts.join(" • "), MAX_STRING_LEN)
  var durationText = extractDurationFromSubtitle(subtitle)
  var fixedCols = Array.isArray(renderer.fixedColumns) ? renderer.fixedColumns : []
  if (!durationText && fixedCols.length > 0) {
    var fc = fixedCols[0] && fixedCols[0].musicResponsiveListItemFixedColumnRenderer
    if (fc) durationText = sanitizeText(joinRuns(fc.text), 24)
  }
  return {
    videoId: videoId,
    title: title,
    subtitle: subtitle,
    durationText: durationText,
    artUrl: bestThumbnailUrl(renderer.thumbnail),
    section: sanitizeText(sectionLabel, 48)
  }
}

function normalizeCardShelf(card, sectionLabel) {
  if (!card || typeof card !== "object") return null
  var videoId = extractWatchVideoId(card, 0)
  if (!videoId) return null
  var title = sanitizeText(joinRuns(card.title), MAX_STRING_LEN)
  if (!title) return null
  var subtitle = sanitizeText(joinRuns(card.subtitle), MAX_STRING_LEN)
  return {
    videoId: videoId,
    title: title,
    subtitle: subtitle,
    durationText: extractDurationFromSubtitle(subtitle),
    artUrl: bestThumbnailUrl(card.thumbnail),
    section: sanitizeText(sectionLabel || joinRuns(card.header && card.header.musicCardShelfHeaderBasicRenderer && card.header.musicCardShelfHeaderBasicRenderer.title), 48)
  }
}

function normalizeSearchResults(raw) {
  var results = []
  var seen = Object.create(null)
  if (!raw || typeof raw !== "object") return results

  function pushItem(item) {
    if (!item || !item.videoId || seen[item.videoId]) return
    if (results.length >= MAX_SEARCH_ITEMS) return
    seen[item.videoId] = true
    results.push(item)
  }

  var tabs = raw.contents && raw.contents.tabbedSearchResultsRenderer && raw.contents.tabbedSearchResultsRenderer.tabs
  var sections = []
  if (Array.isArray(tabs)) {
    for (var t = 0; t < tabs.length && t < 4; t++) {
      var tab = tabs[t] && tabs[t].tabRenderer
      var sl = tab && tab.content && tab.content.sectionListRenderer && tab.content.sectionListRenderer.contents
      if (Array.isArray(sl)) sections = sections.concat(sl)
    }
  } else if (raw.contents && raw.contents.sectionListRenderer && Array.isArray(raw.contents.sectionListRenderer.contents)) {
    sections = raw.contents.sectionListRenderer.contents
  }

  function parseShelf(shelf) {
    if (!shelf || typeof shelf !== "object") return
    var shelfTitle = joinRuns(shelf.title)
    var shelfItems = Array.isArray(shelf.contents) ? shelf.contents : []
    for (var i = 0; i < shelfItems.length && i < 40 && results.length < MAX_SEARCH_ITEMS; i++) {
      var entry = shelfItems[i]
      if (entry && entry.musicResponsiveListItemRenderer) {
        pushItem(normalizeResponsiveItem(entry.musicResponsiveListItemRenderer, shelfTitle))
      }
    }
  }

  for (var s = 0; s < sections.length && s < 45 && results.length < MAX_SEARCH_ITEMS; s++) {
    var sec = sections[s]
    if (!sec || typeof sec !== "object") continue
    if (sec.musicCardShelfRenderer) {
      pushItem(normalizeCardShelf(sec.musicCardShelfRenderer, ""))
      var cardContents = sec.musicCardShelfRenderer.contents
      if (Array.isArray(cardContents)) {
        for (var cc = 0; cc < cardContents.length && cc < 12 && results.length < MAX_SEARCH_ITEMS; cc++) {
          if (cardContents[cc] && cardContents[cc].musicResponsiveListItemRenderer) {
            pushItem(normalizeResponsiveItem(cardContents[cc].musicResponsiveListItemRenderer, ""))
          }
        }
      }
    }
    if (sec.musicShelfRenderer) {
      parseShelf(sec.musicShelfRenderer)
    }
    if (sec.itemSectionRenderer && Array.isArray(sec.itemSectionRenderer.contents)) {
      var itemContents = sec.itemSectionRenderer.contents
      for (var ic = 0; ic < itemContents.length && ic < 20 && results.length < MAX_SEARCH_ITEMS; ic++) {
        var child = itemContents[ic]
        if (!child || typeof child !== "object") continue
        if (child.musicResponsiveListItemRenderer) {
          pushItem(normalizeResponsiveItem(child.musicResponsiveListItemRenderer, ""))
        } else if (child.musicShelfRenderer) {
          parseShelf(child.musicShelfRenderer)
        } else if (child.musicCardShelfRenderer) {
          pushItem(normalizeCardShelf(child.musicCardShelfRenderer, ""))
        }
      }
    }
  }
  return results
}

function repeatGlyph(mode) {
  var m = normalizeRepeatMode(mode)
  if (m === "ONE") return "󰑘"
  if (m === "ALL") return "󰑖"
  return "󰑗"
}

function repeatLabelKey(mode) {
  var m = normalizeRepeatMode(mode)
  if (m === "ONE") return "player.repeatOne"
  if (m === "ALL") return "player.repeatAll"
  return "player.repeatNone"
}

function volumeGlyph(volume, muted) {
  if (muted || volume <= 0) return "󰖁"
  if (volume >= 67) return "󰕾"
  if (volume >= 34) return "󰖀"
  return "󰕿"
}

function compactBarTitle(title) {
  var clean = sanitizeText(title, MAX_BAR_TITLE_LEN)
  return clean
}

function buildTooltip(song, appRunning, tFn) {
  var translate = typeof tFn === "function" ? tFn : function(k) { return k }
  if (!appRunning || !song || !song.hasTrack) {
    return neutralizeMarkup(translate("tooltip.offline"), MAX_TOOLTIP_LEN)
  }
  var title = neutralizeMarkup(song.title, 100)
  var artist = neutralizeMarkup(song.artist, 80)
  var summary = artist !== ""
    ? String(translate("tooltip.trackArtist")).replace("%1", title).replace("%2", artist)
    : title
  var stateKey = song.isPaused ? "tooltip.paused" : "tooltip.playing"
  return neutralizeMarkup(String(translate(stateKey)).replace("%1", summary), MAX_TOOLTIP_LEN)
}

function isYoutubeMusicMpris(player, appPids) {
  if (!player) return false
  var dbus = String(player.dbusName || "")
  if (Array.isArray(appPids) && appPids.length > 0 && dbus) {
    for (var i = 0; i < appPids.length; i++) {
      var pid = String(appPids[i])
      if (pid && dbus.endsWith(".instance" + pid)) return true
    }
  }
  var hay = (dbus + " " + String(player.identity || "") + " " + String(player.desktopEntry || "")).toLowerCase()
  if (hay.indexOf("youtube-music") >= 0 || hay.indexOf("youtube music") >= 0 || hay.indexOf("pear") >= 0) return true
  var url = ""
  try {
    if (player.metadata && player.metadata["xesam:url"]) url = String(player.metadata["xesam:url"]).toLowerCase()
  } catch (e) {}
  if (url.indexOf("music.youtube.com") >= 0) return true
  return false
}

if (typeof module !== "undefined" && module.exports) {
  module.exports = {
    MAX_STRING_LEN: MAX_STRING_LEN,
    MAX_TOOLTIP_LEN: MAX_TOOLTIP_LEN,
    MAX_BAR_TITLE_LEN: MAX_BAR_TITLE_LEN,
    MAX_QUEUE_ITEMS: MAX_QUEUE_ITEMS,
    MAX_SEARCH_ITEMS: MAX_SEARCH_ITEMS,
    clampNumber: clampNumber,
    clampPort: clampPort,
    sanitizeText: sanitizeText,
    neutralizeMarkup: neutralizeMarkup,
    sanitizeVideoId: sanitizeVideoId,
    sanitizePlaylistId: sanitizePlaylistId,
    isAllowedArtHost: isAllowedArtHost,
    sanitizeArtUrl: sanitizeArtUrl,
    formatTime: formatTime,
    normalizeLikeState: normalizeLikeState,
    normalizeRepeatMode: normalizeRepeatMode,
    normalizeVolume: normalizeVolume,
    normalizeSong: normalizeSong,
    normalizeQueue: normalizeQueue,
    normalizeSearchResults: normalizeSearchResults,
    repeatGlyph: repeatGlyph,
    repeatLabelKey: repeatLabelKey,
    volumeGlyph: volumeGlyph,
    compactBarTitle: compactBarTitle,
    buildTooltip: buildTooltip,
    isYoutubeMusicMpris: isYoutubeMusicMpris
  }
}
