#!/usr/bin/env python3
"""Local loopback controller for Pear Desktop (YouTube Music) used by the
Omarchy shell plugin `io.github.carloj005.youtube-music`.

Uses only the Python standard library. Connects exclusively to 127.0.0.1 with
strict timeouts, response byte caps, per-user high-entropy client IDs,
owner-only file permissions, and input validation.
"""

import argparse
import http.client
import json
import os
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

CLIENT_ID_PREFIX = "omarchy-ytm-"
CLIENT_ID_RE = re.compile(r"^omarchy-ytm-[0-9a-f]{32}$")
LEGACY_CLIENT_ID = "omarchy-ytm-panel"
LOOPBACK_HOST = "127.0.0.1"
DEFAULT_PORT = 26538
MIN_PORT = 1024
MAX_PORT = 65535
DEFAULT_TIMEOUT = 2.5
SEARCH_TIMEOUT = 8.0
MAX_STATE_BYTES = 512 * 1024
MAX_QUEUE_BYTES = 1024 * 1024
MAX_SEARCH_BYTES = 2 * 1024 * 1024

VIDEO_ID_RE = re.compile(r"^[A-Za-z0-9_-]{6,32}$")
HYPR_ADDR_RE = re.compile(r"^0x[0-9a-fA-F]+$")
YT_MUSIC_CLASS = "com.github.th-ch.youtube-music"
YT_MUSIC_BIN = "/usr/bin/youtube-music"
YT_MUSIC_OPT_PREFIX = "/opt/YouTube Music/youtube-music"


def config_path():
    xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(xdg, "YouTube Music", "config.json")


def token_cache_path():
    xdg = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    return os.path.join(xdg, "omarchy-youtube-music", "token.json")


def generate_client_id():
    return CLIENT_ID_PREFIX + secrets.token_hex(16)


def find_authorized_client_id(auth_clients):
    if not isinstance(auth_clients, list):
        return ""
    for item in auth_clients:
        if isinstance(item, str) and CLIENT_ID_RE.match(item):
            return item
    return ""


def ensure_private_dir(directory):
    """Ensure directory exists with owner-only 0700 permissions."""
    os.makedirs(directory, mode=0o700, exist_ok=True)
    try:
        os.chmod(directory, 0o700)
    except OSError:
        pass


def copy_file_private(src, dst):
    """Atomically copy a regular file with owner-only 0600 permissions before writing."""
    if os.path.islink(src) or os.path.islink(dst):
        raise OSError("refusing_symlink_target")
    dst_dir = os.path.dirname(dst)
    ensure_private_dir(dst_dir)
    open_src_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    src_fd = os.open(src, open_src_flags)
    try:
        if not stat.S_ISREG(os.fstat(src_fd).st_mode):
            raise OSError("refusing_non_regular_source")
        tmp_fd, tmp_path = tempfile.mkstemp(prefix=".ytm-bak-", dir=dst_dir)
        try:
            os.fchmod(tmp_fd, 0o600)
            with os.fdopen(src_fd, "rb") as src_fh:
                src_fd = -1
                with os.fdopen(tmp_fd, "wb") as dst_fh:
                    tmp_fd = -1
                    shutil.copyfileobj(src_fh, dst_fh)
            os.replace(tmp_path, dst)
        finally:
            if tmp_fd >= 0:
                try:
                    os.close(tmp_fd)
                except OSError:
                    pass
            if os.path.exists(tmp_path):
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
    finally:
        if src_fd >= 0:
            try:
                os.close(src_fd)
            except OSError:
                pass


def write_json_atomic_private(path, obj, indent=None):
    """Atomically write JSON with owner-only 0600 permissions; refuse symlinks."""
    if os.path.islink(path):
        raise OSError("refusing_symlink_target")
    directory = os.path.dirname(path)
    ensure_private_dir(directory)
    fd, tmp_path = tempfile.mkstemp(prefix=".ytm-", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            if indent is not None:
                json.dump(obj, fh, indent=indent)
                fh.write("\n")
            else:
                json.dump(obj, fh)
        os.replace(tmp_path, path)
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def validate_port(port):
    try:
        p = int(port)
    except (TypeError, ValueError):
        return DEFAULT_PORT
    if p < MIN_PORT or p > MAX_PORT:
        return DEFAULT_PORT
    return p


def read_ytm_config():
    path = config_path()
    if os.path.islink(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
            return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def config_flags(cfg):
    options = cfg.get("options") if isinstance(cfg.get("options"), dict) else {}
    plugins = cfg.get("plugins") if isinstance(cfg.get("plugins"), dict) else {}
    api_cfg = plugins.get("api-server") if isinstance(plugins.get("api-server"), dict) else {}
    auth_clients = api_cfg.get("authorizedClients")
    if not isinstance(auth_clients, list):
        auth_clients = []
    client_id = find_authorized_client_id(auth_clients)
    return {
        "configApiEnabled": bool(api_cfg.get("enabled", False)),
        "configBackgroundEnabled": bool(options.get("tray", False)) and not bool(options.get("appVisible", True)),
        "configTrayEnabled": bool(options.get("tray", False)),
        "configApiPort": validate_port(api_cfg.get("port", DEFAULT_PORT)),
        "configAuthStrategy": str(api_cfg.get("authStrategy", "AUTH_AT_FIRST")),
        "configClientId": client_id,
        "configClientAuthorized": bool(client_id),
    }


def load_cached_auth(port):
    path = token_cache_path()
    if os.path.islink(path):
        return "", ""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict) and data.get("port") == port:
            tok = data.get("accessToken")
            cid = data.get("clientId")
            valid_tok = tok if isinstance(tok, str) and 8 <= len(tok) <= 4096 else ""
            valid_cid = cid if isinstance(cid, str) and CLIENT_ID_RE.match(cid) else ""
            return valid_tok, valid_cid
    except (OSError, ValueError):
        pass
    return "", ""


def save_cached_auth(port, token, client_id):
    write_json_atomic_private(
        token_cache_path(),
        {"port": port, "clientId": client_id, "accessToken": token, "savedAt": int(time.time())},
    )


def find_ytm_main_pids():
    """Return PIDs of main Pear Desktop (youtube-music) Electron processes."""
    pids = []
    uid = os.getuid()
    try:
        entries = os.listdir("/proc")
    except OSError:
        return pids
    for entry in entries:
        if not entry.isdigit():
            continue
        pid = int(entry)
        proc_dir = f"/proc/{pid}"
        try:
            if os.stat(proc_dir).st_uid != uid:
                continue
            with open(os.path.join(proc_dir, "cmdline"), "rb") as fh:
                raw = fh.read(4096)
        except OSError:
            continue
        if not raw:
            continue
        argv = [part.decode("utf-8", errors="ignore") for part in raw.split(b"\x00") if part]
        if not argv:
            continue
        exe = argv[0]
        if exe != YT_MUSIC_OPT_PREFIX and not exe.endswith("/youtube-music"):
            continue
        if any(arg.startswith("--type=") for arg in argv[1:]):
            continue
        pids.append(pid)
    return pids


def inspect_hyprland_window():
    """Check Hyprland client list for Pear Desktop window state."""
    info = {"windowExists": False, "windowVisible": False, "windowAddress": "", "windowWorkspace": ""}
    try:
        res = subprocess.run(
            ["hyprctl", "clients", "-j"],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        if res.returncode != 0 or not res.stdout.strip():
            return info
        clients = json.loads(res.stdout)
        if not isinstance(clients, list):
            return info
        for client in clients:
            if not isinstance(client, dict):
                continue
            cls = str(client.get("class") or client.get("initialClass") or "")
            if cls != YT_MUSIC_CLASS:
                continue
            addr = str(client.get("address") or "")
            ws = client.get("workspace") if isinstance(client.get("workspace"), dict) else {}
            ws_name = str(ws.get("name") or "")
            info["windowExists"] = True
            info["windowAddress"] = addr if HYPR_ADDR_RE.match(addr) else ""
            info["windowWorkspace"] = ws_name
            info["windowVisible"] = not ws_name.startswith("special:")
            return info
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return info


def active_hyprland_workspace():
    try:
        res = subprocess.run(
            ["hyprctl", "activeworkspace", "-j"],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            data = json.loads(res.stdout)
            if isinstance(data, dict) and data.get("id") is not None:
                return str(data["id"])
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return ""


class LoopbackClient:
    """Persistent HTTP/1.1 client strictly locked to 127.0.0.1."""

    def __init__(self, port, timeout=DEFAULT_TIMEOUT, allow_auto_auth=False, client_id=""):
        self.port = validate_port(port)
        self.timeout = timeout
        self.allow_auto_auth = allow_auto_auth
        cached_token, cached_cid = load_cached_auth(self.port)
        self.client_id = client_id if CLIENT_ID_RE.match(str(client_id or "")) else cached_cid
        # Discard cached token if config rotated to a different client ID.
        if self.client_id and cached_cid and self.client_id != cached_cid:
            self.token = ""
        else:
            self.token = cached_token
        self.conn = None
        self.reachable = False
        self.auth_required = False

    def _connect(self):
        if self.conn is None:
            self.conn = http.client.HTTPConnection(LOOPBACK_HOST, self.port, timeout=self.timeout)
        return self.conn

    def close(self):
        if self.conn is not None:
            try:
                self.conn.close()
            except OSError:
                pass
            self.conn = None

    def _raw_request(self, method, path, body_obj=None, max_bytes=MAX_STATE_BYTES, use_auth=True):
        headers = {"Accept": "application/json"}
        body_bytes = None
        if body_obj is not None:
            body_bytes = json.dumps(body_obj).encode("utf-8")
            headers["Content-Type"] = "application/json"
        if use_auth and self.token:
            headers["Authorization"] = f"Bearer {self.token}"

        last_err = None
        for attempt in range(2):
            conn = self._connect()
            try:
                conn.request(method, path, body=body_bytes, headers=headers)
                resp = conn.getresponse()
                self.reachable = True
                raw = resp.read(max_bytes + 1)
                if len(raw) > max_bytes:
                    self.close()
                    return resp.status, None, "response_too_large"
                if resp.status == 204 or not raw:
                    return resp.status, None, None
                try:
                    parsed = json.loads(raw.decode("utf-8"))
                except ValueError:
                    return resp.status, None, "invalid_json"
                return resp.status, parsed, None
            except (http.client.HTTPException, OSError, TimeoutError) as exc:
                last_err = exc
                self.close()
                if attempt == 0 and isinstance(exc, http.client.RemoteDisconnected):
                    continue
                return 0, None, str(exc)
        return 0, None, str(last_err)

    def authorize(self):
        cid = self.client_id if CLIENT_ID_RE.match(self.client_id) else generate_client_id()
        status, data, err = self._raw_request("POST", f"/auth/{cid}", use_auth=False)
        if status == 200 and isinstance(data, dict) and isinstance(data.get("accessToken"), str):
            self.client_id = cid
            self.token = data["accessToken"]
            try:
                save_cached_auth(self.port, self.token, self.client_id)
            except OSError:
                pass
            self.auth_required = False
            return True, None
        if status == 403:
            self.auth_required = True
            return False, "authorization_denied"
        return False, err or f"http_{status}"

    def request(self, method, path, body_obj=None, max_bytes=MAX_STATE_BYTES):
        status, data, err = self._raw_request(method, path, body_obj=body_obj, max_bytes=max_bytes)
        if status == 401:
            if self.allow_auto_auth:
                ok, auth_err = self.authorize()
                if ok:
                    return self._raw_request(method, path, body_obj=body_obj, max_bytes=max_bytes)
                return 401, None, auth_err
            self.auth_required = True
            return 401, None, "unauthorized"
        return status, data, err


def fetch_snapshot(port, include_queue=False):
    cfg = read_ytm_config()
    flags = config_flags(cfg)
    pids = find_ytm_main_pids()
    win = inspect_hyprland_window()
    allow_auto = flags["configClientAuthorized"] or flags["configAuthStrategy"] == "NONE"

    result = {
        "ok": True,
        "port": validate_port(port),
        "appRunning": len(pids) > 0,
        "appPids": pids,
        "windowExists": win["windowExists"],
        "windowVisible": win["windowVisible"],
        "windowWorkspace": win["windowWorkspace"],
        "configApiEnabled": flags["configApiEnabled"],
        "configBackgroundEnabled": flags["configBackgroundEnabled"],
        "configApiPort": flags["configApiPort"],
        "apiReachable": False,
        "authRequired": False,
        "song": None,
        "volume": None,
        "likeState": None,
        "repeatMode": None,
        "shuffle": None,
        "queue": None,
    }

    client = LoopbackClient(
        port,
        timeout=DEFAULT_TIMEOUT,
        allow_auto_auth=allow_auto,
        client_id=flags["configClientId"],
    )
    try:
        status, song, _ = client.request("GET", "/api/v1/song", max_bytes=MAX_STATE_BYTES)
        result["apiReachable"] = client.reachable
        result["authRequired"] = client.auth_required
        if not client.reachable or client.auth_required:
            return result
        if status == 200 and isinstance(song, dict):
            result["song"] = song

        st_v, vol, _ = client.request("GET", "/api/v1/volume", max_bytes=MAX_STATE_BYTES)
        if st_v == 200 and isinstance(vol, dict):
            result["volume"] = vol

        st_l, like, _ = client.request("GET", "/api/v1/like-state", max_bytes=MAX_STATE_BYTES)
        if st_l == 200 and isinstance(like, dict):
            result["likeState"] = like

        st_r, rep, _ = client.request("GET", "/api/v1/repeat-mode", max_bytes=MAX_STATE_BYTES)
        if st_r == 200 and isinstance(rep, dict):
            result["repeatMode"] = rep

        st_s, shuf, _ = client.request("GET", "/api/v1/shuffle", max_bytes=MAX_STATE_BYTES)
        if st_s == 200 and isinstance(shuf, dict):
            result["shuffle"] = shuf

        if include_queue:
            st_q, queue, _ = client.request("GET", "/api/v1/queue", max_bytes=MAX_QUEUE_BYTES)
            if st_q == 200 and isinstance(queue, dict):
                result["queue"] = queue
    finally:
        client.close()
    return result


def queue_find_video_index(queue_obj, video_id, prefer_index=None):
    if not isinstance(queue_obj, dict):
        return -1
    items = queue_obj.get("items")
    if not isinstance(items, list):
        return -1
    matches = []
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            continue
        renderer = item.get("playlistPanelVideoRenderer")
        if not isinstance(renderer, dict):
            wrapper = item.get("playlistPanelVideoWrapperRenderer")
            if isinstance(wrapper, dict):
                primary = wrapper.get("primaryRenderer")
                if isinstance(primary, dict):
                    renderer = primary.get("playlistPanelVideoRenderer")
        if isinstance(renderer, dict) and renderer.get("videoId") == video_id:
            matches.append(idx)
    if not matches:
        return -1
    if prefer_index is not None and prefer_index in matches:
        return prefer_index
    if prefer_index is not None:
        after = [m for m in matches if m >= prefer_index]
        if after:
            return after[0]
    return matches[-1]


def queue_selected_index(queue_obj):
    if not isinstance(queue_obj, dict):
        return -1
    items = queue_obj.get("items")
    if not isinstance(items, list):
        return -1
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            continue
        renderer = item.get("playlistPanelVideoRenderer")
        if not isinstance(renderer, dict):
            wrapper = item.get("playlistPanelVideoWrapperRenderer")
            if isinstance(wrapper, dict):
                primary = wrapper.get("primaryRenderer")
                if isinstance(primary, dict):
                    renderer = primary.get("playlistPanelVideoRenderer")
        if isinstance(renderer, dict) and renderer.get("selected") is True:
            return idx
    return -1


def run_action(port, name, args_list, include_queue=False):
    cfg = read_ytm_config()
    flags = config_flags(cfg)
    allow_auto = flags["configClientAuthorized"] or flags["configAuthStrategy"] == "NONE"
    client = LoopbackClient(
        port,
        timeout=DEFAULT_TIMEOUT,
        allow_auto_auth=allow_auto,
        client_id=flags["configClientId"],
    )
    try:
        simple_posts = {
            "toggle-play": "/api/v1/toggle-play",
            "play": "/api/v1/play",
            "pause": "/api/v1/pause",
            "next": "/api/v1/next",
            "previous": "/api/v1/previous",
            "like": "/api/v1/like",
            "dislike": "/api/v1/dislike",
            "shuffle": "/api/v1/shuffle",
            "toggle-mute": "/api/v1/toggle-mute",
        }
        status = 0
        err = None
        if name in simple_posts:
            status, _, err = client.request("POST", simple_posts[name])
        elif name == "switch-repeat":
            status, _, err = client.request("POST", "/api/v1/switch-repeat", {"iteration": 1})
        elif name == "set-volume":
            if not args_list:
                return {"ok": False, "error": "missing_volume"}
            vol = max(0, min(100, int(round(float(args_list[0])))))
            status, _, err = client.request("POST", "/api/v1/volume", {"volume": vol})
        elif name in ("seek-to", "go-back", "go-forward"):
            if not args_list:
                return {"ok": False, "error": "missing_seconds"}
            sec = max(0.0, min(86400.0, float(args_list[0])))
            status, _, err = client.request("POST", f"/api/v1/{name}", {"seconds": sec})
        elif name == "queue-jump":
            if not args_list:
                return {"ok": False, "error": "missing_index"}
            idx = max(0, min(500, int(args_list[0])))
            status, _, err = client.request("PATCH", "/api/v1/queue", {"index": idx})
            include_queue = True
        elif name == "queue-remove":
            if not args_list:
                return {"ok": False, "error": "missing_index"}
            idx = max(0, min(500, int(args_list[0])))
            status, _, err = client.request("DELETE", f"/api/v1/queue/{idx}")
            include_queue = True
        elif name == "queue-move":
            if len(args_list) < 2:
                return {"ok": False, "error": "missing_indices"}
            from_idx = max(0, min(500, int(args_list[0])))
            to_idx = max(0, min(500, int(args_list[1])))
            status, _, err = client.request("PATCH", f"/api/v1/queue/{from_idx}", {"toIndex": to_idx})
            include_queue = True
        elif name == "queue-clear":
            status, _, err = client.request("DELETE", "/api/v1/queue")
            include_queue = True
        elif name == "queue-add":
            if not args_list or not VIDEO_ID_RE.match(args_list[0]):
                return {"ok": False, "error": "invalid_video_id"}
            pos = args_list[1] if len(args_list) > 1 else "INSERT_AT_END"
            if pos not in ("INSERT_AT_END", "INSERT_AFTER_CURRENT_VIDEO"):
                pos = "INSERT_AT_END"
            status, _, err = client.request("POST", "/api/v1/queue", {"videoId": args_list[0], "insertPosition": pos})
            include_queue = True
        elif name == "play-video":
            if not args_list or not VIDEO_ID_RE.match(args_list[0]):
                return {"ok": False, "error": "invalid_video_id"}
            vid = args_list[0]
            _, q_before, _ = client.request("GET", "/api/v1/queue", max_bytes=MAX_QUEUE_BYTES)
            cur_idx = queue_selected_index(q_before)
            before_len = len(q_before.get("items", [])) if isinstance(q_before, dict) and isinstance(q_before.get("items"), list) else 0
            target_hint = (cur_idx + 1) if cur_idx >= 0 else before_len
            status, _, err = client.request(
                "POST",
                "/api/v1/queue",
                {"videoId": vid, "insertPosition": "INSERT_AFTER_CURRENT_VIDEO"},
            )
            if status in (200, 204):
                jumped = False
                for _ in range(8):
                    time.sleep(0.18)
                    st_q, q_now, _ = client.request("GET", "/api/v1/queue", max_bytes=MAX_QUEUE_BYTES)
                    if st_q != 200 or not isinstance(q_now, dict):
                        continue
                    items_now = q_now.get("items") if isinstance(q_now.get("items"), list) else []
                    found_idx = queue_find_video_index(q_now, vid, prefer_index=target_hint)
                    if found_idx >= 0 and (len(items_now) > before_len or found_idx == target_hint or before_len == 0):
                        client.request("PATCH", "/api/v1/queue", {"index": found_idx})
                        time.sleep(0.12)
                        client.request("POST", "/api/v1/play")
                        jumped = True
                        break
                if not jumped:
                    client.request("POST", "/api/v1/next")
                    client.request("POST", "/api/v1/play")
            include_queue = True
        else:
            return {"ok": False, "error": f"unknown_action:{name}"}

        if status not in (200, 204):
            return {
                "ok": False,
                "error": err or f"http_{status}",
                "authRequired": client.auth_required,
                "apiReachable": client.reachable,
            }
    finally:
        client.close()

    time.sleep(0.14)
    snap = fetch_snapshot(port, include_queue=include_queue)
    snap["action"] = name
    return snap


def prune_search_noise(node, depth=0):
    """Strip bulky Innertube tracking metadata while keeping contents intact."""
    if depth > 28:
        return None
    if isinstance(node, list):
        return [prune_search_noise(x, depth + 1) for x in node[:45]]
    if isinstance(node, dict):
        skip = {
            "trackingParams",
            "clickTrackingParams",
            "responseContext",
            "loggingDirectives",
            "accessibility",
            "menu",
            "badges",
        }
        out = {}
        for k, v in node.items():
            if k in skip:
                continue
            out[k] = prune_search_noise(v, depth + 1)
        return out
    return node


def run_search(port, query):
    clean_query = re.sub(r"[\x00-\x1f\x7f]+", " ", str(query or "")).strip()[:160]
    if not clean_query:
        return {"ok": True, "query": "", "data": {}}
    cfg = read_ytm_config()
    flags = config_flags(cfg)
    allow_auto = flags["configClientAuthorized"] or flags["configAuthStrategy"] == "NONE"
    client = LoopbackClient(
        port,
        timeout=SEARCH_TIMEOUT,
        allow_auto_auth=allow_auto,
        client_id=flags["configClientId"],
    )
    try:
        status, data, err = client.request(
            "POST",
            "/api/v1/search",
            {"query": clean_query},
            max_bytes=MAX_SEARCH_BYTES,
        )
        if status != 200 or not isinstance(data, dict):
            return {
                "ok": False,
                "query": clean_query,
                "error": err or f"http_{status}",
                "authRequired": client.auth_required,
                "apiReachable": client.reachable,
            }
        trimmed = {"contents": prune_search_noise(data.get("contents"))}
        return {"ok": True, "query": clean_query, "data": trimmed}
    finally:
        client.close()


def clear_window_maximized():
    """Clear Pear Desktop's window-maximized flag before background launch.

    Pear Desktop calls BrowserWindow.maximize() at startup when
    window-maximized is true without checking options.appVisible, which causes
    Electron on Wayland/Hyprland to map the window visibly. Only touches
    config.json when the user has already opted into background tray mode.
    """
    path = config_path()
    if os.path.islink(path):
        return
    cfg = read_ytm_config()
    flags = config_flags(cfg)
    if not flags["configBackgroundEnabled"] or cfg.get("window-maximized") is not True:
        return
    cfg["window-maximized"] = False
    try:
        write_json_atomic_private(path, cfg, indent="\t")
    except OSError:
        pass


def launch_detached_ytm(background=False):
    if not os.path.exists(YT_MUSIC_BIN):
        return False, "youtube_music_not_found"
    if background:
        clear_window_maximized()
    with open(os.devnull, "rb") as devnull_in, open(os.devnull, "wb") as devnull_out:
        subprocess.Popen(
            [YT_MUSIC_BIN],
            stdin=devnull_in,
            stdout=devnull_out,
            stderr=devnull_out,
            start_new_session=True,
            close_fds=True,
        )
    return True, None


def setup_background(port, restart=False):
    path = config_path()
    if os.path.islink(path):
        return {"ok": False, "error": "refusing_symlink_config"}
    ensure_private_dir(os.path.dirname(path))
    cfg = read_ytm_config()

    if os.path.exists(path):
        backup = f"{path}.bak.{int(time.time())}"
        try:
            copy_file_private(path, backup)
        except FileNotFoundError:
            pass
        except OSError as exc:
            return {"ok": False, "error": str(exc)}

    options = cfg.get("options") if isinstance(cfg.get("options"), dict) else {}
    options["tray"] = True
    options["appVisible"] = False
    cfg["options"] = options
    # Prevent Pear Desktop's startup maximize() from forcing the window visible.
    cfg["window-maximized"] = False

    plugins = cfg.get("plugins") if isinstance(cfg.get("plugins"), dict) else {}
    api_cfg = plugins.get("api-server") if isinstance(plugins.get("api-server"), dict) else {}
    existing_secret = api_cfg.get("secret")
    if not isinstance(existing_secret, str) or len(existing_secret) < 16:
        existing_secret = secrets.token_urlsafe(32)
    authorized = api_cfg.get("authorizedClients")
    if not isinstance(authorized, list):
        authorized = []
    # Remove any legacy predictable client ID so other local accounts cannot mint tokens.
    authorized = [c for c in authorized if c != LEGACY_CLIENT_ID]
    client_id = find_authorized_client_id(authorized)
    if not client_id:
        client_id = generate_client_id()
        authorized.append(client_id)

    api_cfg.update({
        "enabled": True,
        "hostname": LOOPBACK_HOST,
        "port": validate_port(port),
        "authStrategy": "AUTH_AT_FIRST",
        "secret": existing_secret,
        "authorizedClients": authorized,
        "useHttps": False,
        "certPath": "",
        "keyPath": "",
    })
    plugins["api-server"] = api_cfg
    cfg["plugins"] = plugins

    try:
        write_json_atomic_private(path, cfg, indent="\t")
    except OSError as exc:
        return {"ok": False, "error": str(exc)}

    # Clear stale cached token since secret or client ID may have rotated.
    try:
        if not os.path.islink(token_cache_path()):
            os.unlink(token_cache_path())
    except OSError:
        pass

    if restart:
        pids = find_ytm_main_pids()
        for pid in pids:
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass
        deadline = time.time() + 5.0
        while time.time() < deadline and find_ytm_main_pids():
            time.sleep(0.15)
        ok, err = launch_detached_ytm(background=True)
        if not ok:
            return {"ok": False, "error": err}
        # Wait briefly for API server to begin accepting connections and ensure
        # no window stayed mapped on screen.
        api_deadline = time.time() + 7.0
        while time.time() < api_deadline:
            win = inspect_hyprland_window()
            if win["windowVisible"] and win["windowAddress"]:
                hide_window(port)
            snap = fetch_snapshot(port, include_queue=True)
            if snap.get("apiReachable"):
                if snap.get("windowVisible"):
                    hide_window(port)
                    snap = fetch_snapshot(port, include_queue=True)
                snap["restarted"] = True
                return snap
            time.sleep(0.35)

    snap = fetch_snapshot(port, include_queue=False)
    snap["configured"] = True
    snap["restarted"] = bool(restart)
    return snap


def hypr_dispatch_lua(expr):
    """Run a Hyprland Lua dispatcher expression safely."""
    res = subprocess.run(
        ["hyprctl", "dispatch", expr],
        capture_output=True,
        text=True,
        timeout=2.0,
        check=False,
    )
    return res.returncode == 0 and "error:" not in (res.stdout + res.stderr).lower()


def hide_window(port):
    win = inspect_hyprland_window()
    if not win["windowExists"] or not win["windowAddress"]:
        return {"ok": True, "windowVisible": False}
    cfg = read_ytm_config()
    flags = config_flags(cfg)
    addr = win["windowAddress"]
    if not HYPR_ADDR_RE.match(addr):
        return {"ok": False, "error": "invalid_window_address"}
    # Only close-to-tray when both config has tray enabled AND the running
    # instance has loaded the new config (indicated by the API server responding).
    tray_live = False
    if flags["configTrayEnabled"]:
        probe = LoopbackClient(port, timeout=1.0, allow_auto_auth=False)
        try:
            probe.request("GET", "/api/v1/song", max_bytes=MAX_STATE_BYTES)
            tray_live = probe.reachable
        finally:
            probe.close()
    if tray_live:
        # With Pear Desktop tray active, closing the window hides it to tray.
        ok = hypr_dispatch_lua(f'hl.dsp.window.close({{ window = "address:{addr}" }})')
        if not ok:
            # Fallback to special workspace if close dispatcher is unavailable.
            hypr_dispatch_lua(
                f'hl.dsp.window.move({{ workspace = "special:ytmusic", follow = false, window = "address:{addr}" }})'
            )
    else:
        # Without live tray mode, closing would quit the app — tuck into a special workspace instead.
        hypr_dispatch_lua(
            f'hl.dsp.window.move({{ workspace = "special:ytmusic", follow = false, window = "address:{addr}" }})'
        )
    time.sleep(0.25)
    after = inspect_hyprland_window()
    return {"ok": True, "windowVisible": after["windowVisible"], "windowExists": after["windowExists"]}


def show_window():
    win = inspect_hyprland_window()
    if win["windowExists"] and win["windowAddress"] and win["windowWorkspace"].startswith("special:"):
        ws = active_hyprland_workspace() or "1"
        if not re.match(r"^[0-9]+$", ws):
            ws = "1"
        addr = win["windowAddress"]
        if not HYPR_ADDR_RE.match(addr):
            return {"ok": False, "error": "invalid_window_address"}
        hypr_dispatch_lua(f'hl.dsp.window.move({{ workspace = "{ws}", window = "address:{addr}" }})')
        hypr_dispatch_lua(f'hl.dsp.focus({{ window = "address:{addr}" }})')
        return {"ok": True, "windowVisible": True}
    # Running youtube-music triggers Electron's second-instance handler to show/focus.
    ok, err = launch_detached_ytm(background=False)
    return {"ok": ok, "error": err, "windowVisible": ok}


def main():
    parser = argparse.ArgumentParser(description="YouTube Music (Pear Desktop) local controller")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_snap = sub.add_parser("snapshot")
    p_snap.add_argument("--include-queue", action="store_true")

    p_act = sub.add_parser("action")
    p_act.add_argument("name")
    p_act.add_argument("extra", nargs="*")
    p_act.add_argument("--include-queue", action="store_true")

    p_search = sub.add_parser("search")
    p_search.add_argument("query")

    sub.add_parser("authorize")

    p_setup = sub.add_parser("setup-background")
    p_setup.add_argument("--restart", action="store_true")

    sub.add_parser("launch-background")
    sub.add_parser("hide-window")
    sub.add_parser("show-window")

    args = parser.parse_args()
    port = validate_port(args.port)

    if args.cmd == "snapshot":
        out = fetch_snapshot(port, include_queue=args.include_queue)
    elif args.cmd == "action":
        out = run_action(port, args.name, args.extra, include_queue=args.include_queue)
    elif args.cmd == "search":
        out = run_search(port, args.query)
    elif args.cmd == "authorize":
        cfg = read_ytm_config()
        flags = config_flags(cfg)
        client = LoopbackClient(
            port,
            timeout=15.0,
            allow_auto_auth=False,
            client_id=flags["configClientId"],
        )
        try:
            ok, err = client.authorize()
        finally:
            client.close()
        out = fetch_snapshot(port, include_queue=True) if ok else {"ok": False, "error": err}
    elif args.cmd == "setup-background":
        out = setup_background(port, restart=args.restart)
    elif args.cmd == "launch-background":
        ok, err = launch_detached_ytm(background=True)
        if ok:
            time.sleep(0.8)
            win = inspect_hyprland_window()
            if win["windowVisible"] and win["windowAddress"]:
                hide_window(port)
        out = fetch_snapshot(port, include_queue=False)
        out["ok"] = ok
        if err:
            out["error"] = err
    elif args.cmd == "hide-window":
        out = hide_window(port)
    elif args.cmd == "show-window":
        out = show_window()
    else:
        out = {"ok": False, "error": "unknown_command"}

    sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
