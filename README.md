# YouTube Music for Omarchy

Control **YouTube Music** ([Pear Desktop](https://github.com/pear-devs/pear-desktop)) completely in the background from the Omarchy bar—without ever opening the app window.

![YouTube Music Omarchy panel preview](preview.png)

## Features

- **Full background playback control**: play/pause, previous/next, seek bar with `-10s` / `+10s` buttons, like/dislike, shuffle, repeat (`Off` / `All` / `One`), and dedicated YouTube Music volume slider with mute toggle.
- **Live queue management**: view the full Up Next queue, jump to any track, reorder tracks up/down (mouse or `Ctrl+Up`/`Ctrl+Down`), remove items, or clear the queue.
- **Background YouTube Music search**: search songs, artists, and videos directly from the panel, play immediately, insert as Play Next, or append to the end of the queue—without interrupting current playback while typing.
- **Background window management**: launch YouTube Music hidden in tray, hide an open window back to tray without quitting, or bring the window up on demand.
- **Graceful MPRIS fallback**: displays track info and basic transport controls immediately via MPRIS even before enabling Pear Desktop's local API server.
- **Native Omarchy design & live i18n**: follows Omarchy theme colors, fonts, spacing, and reduced-motion settings, with live English (`en`) and Italian (`it`) translations via `Commons.Translations`.

## Install

```bash
omarchy plugin add https://github.com/Carloj005/omarchy-youtube-music --enable
```

## Remove

```bash
omarchy plugin remove io.github.carloj005.youtube-music
```

To also remove the locally cached API auth token:

```bash
rm -rf ~/.cache/omarchy-youtube-music
```

## External Dependencies

All tools run with standard user permissions; no elevated privileges are required.

- **[Pear Desktop](https://github.com/pear-devs/pear-desktop)** (`/usr/bin/youtube-music`): provides YouTube Music playback, tray mode, and the local loopback `api-server` plugin.
- **Python 3 (`python3`)**: runs `bin/ytm-ctl.py` using only the Python standard library (no external packages).
- **Hyprland (`hyprctl`)**: ships with Omarchy; used to inspect and hide/show the YouTube Music window.

## Enabling Full Background Mode

This plugin never modifies `~/.config/YouTube Music/config.json` automatically on install or startup.

To unlock full API control (likes, volume, shuffle, repeat, queue editing, and search) with YouTube Music hidden in the background:

1. Open the panel from the Omarchy bar.
2. Click **Enable & restart in background** (or **Write config only** to apply on your next manual restart).
3. The helper creates a timestamped backup of `~/.config/YouTube Music/config.json` (`0600`), preserves your existing plugins/settings, enables `options.tray: true`, `options.appVisible: false`, and `plugins["api-server"]` bound strictly to `127.0.0.1` with `authStrategy: "AUTH_AT_FIRST"` and a per-user 128-bit random client ID.

## Security & Local Network Behavior

- **Loopback only**: `bin/ytm-ctl.py` communicates strictly with `127.0.0.1` on the configured port (default `26538`) with hard socket timeouts and response size caps. The plugin makes no direct requests to external hosts.
- **Per-user local auth**: uses `AUTH_AT_FIRST` with a generated 128-bit random client ID stored only in owner-only (`0600`) user config and token cache files (`~/.cache/omarchy-youtube-music/token.json`).
- **Disclosed local polling**: periodic polling of `127.0.0.1` while the panel is closed can be toggled off (`backgroundPollingEnabled`) or tuned (`pollIntervalSec`) in widget settings.
- **Plain-text UI safety**: all untrusted metadata (titles, artists, albums, queue, search results) is rendered with `Text.PlainText`, URLs are restricted to trusted YouTube/Google HTTPS media hosts, and shared tooltip strings are markup-neutralized.

## Usage

### Bar Controls

| Action | Behavior |
|---|---|
| Left-click | Open / close panel |
| Middle-click | Play / pause |
| Right-click | Toggle mute (or next track in MPRIS fallback) |
| Mouse wheel | Adjust YouTube Music volume ±5% (or prev/next in MPRIS fallback) |

### Keyboard Shortcuts (Panel Open)

| Key | Action |
|---|---|
| `1` / `2` / `3` | Switch between Player, Queue, and Search tabs |
| `/` | Jump straight to Search input |
| `Space` | Play / pause (on Player tab) |
| `Left` / `Right` (`h` / `l`) | Seek `-10s` / `+10s` (on Player tab) |
| `n` / `p` | Next / previous track (outside Search tab) |
| `m` / `s` / `r` | Toggle mute / shuffle / cycle repeat (outside Search tab) |
| `Up` / `Down` (`k` / `j`) | Navigate Queue or Search results (`Enter` plays selected item) |
| `Ctrl+Up` / `Ctrl+Down` | Reorder selected track in Queue |
| `Delete` / `x` | Remove selected track from Queue |
| `Tab` / `Shift+Tab` | Switch to neighboring Omarchy bar panel |
| `Esc` | Clear search input or close panel |

### Settings (`shell.json` / `omarchy bar set`)

| Key | Type | Default | Description |
|---|---|---|---|
| `apiPort` | integer | `26538` | Local loopback port for Pear Desktop's API server |
| `showBarTitle` | boolean | `false` | Show a compact track title beside the bar icon (horizontal bars) |
| `backgroundPollingEnabled` | boolean | `true` | Poll local loopback API while panel is closed |
| `pollIntervalSec` | integer | `3` | Background poll interval in seconds (`2`–`30`) |
| `artSize` | integer | `88` | Album art tile size in pixels (`56`–`128`) |
| `youtubeAccent` | boolean | `true` | Use YouTube Music red accent instead of the theme accent |

Example:

```bash
omarchy bar set io.github.carloj005.youtube-music showBarTitle true --json
omarchy bar move io.github.carloj005.youtube-music --section right
```

### IPC

```bash
omarchy-shell io.github.carloj005.youtube-music toggle
omarchy-shell io.github.carloj005.youtube-music open
omarchy-shell io.github.carloj005.youtube-music close
```

## Testing

```bash
node tests/test_model.js
omarchy plugin validate .
```

## License

[MIT](LICENSE)
