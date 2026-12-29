#!/usr/bin/env python3
"""Read-only web dashboard for lto_charm.

Standard-library only. Reads status from the daemon's Unix control socket and
renders a small HTML page and a JSON status endpoint.
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import socket
import sys
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_CONFIG_PATH = "/etc/lto_charm/config.toml"
DEFAULT_SOCKET = "/run/lto_charm/control.sock"
DEFAULT_BIND = "127.0.0.1"
DEFAULT_PORT = 8080

MAX_RESPONSE_BYTES = 1024 * 1024

DEFAULT_SETTINGS = {
    "control_socket": DEFAULT_SOCKET,
    "bind": DEFAULT_BIND,
    "port": DEFAULT_PORT,
}

_UNIT_NAMES = ("B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB")


@dataclass(frozen=True, init=False)
class Settings:
    socket_path: str
    bind: str
    port: int

    def __init__(
        self,
        socket_path=None,
        bind=DEFAULT_BIND,
        port=DEFAULT_PORT,
        *,
        socket=None,
        control_socket=None,
    ):
        chosen = socket_path
        if chosen is None:
            chosen = socket
        if chosen is None:
            chosen = control_socket
        if chosen is None:
            chosen = DEFAULT_SOCKET
        object.__setattr__(self, "socket_path", chosen)
        object.__setattr__(self, "bind", DEFAULT_BIND if bind is None else bind)
        object.__setattr__(self, "port", DEFAULT_PORT if port is None else port)

    @property
    def socket(self):
        return self.socket_path

    @property
    def control_socket(self):
        return self.socket_path


def _strip_comment(line):
    out = []
    in_string = False
    escaped = False
    for ch in line:
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        else:
            if ch == "#":
                break
            out.append(ch)
            if ch == '"':
                in_string = True
    return "".join(out)


def _parse_quoted_string(value, line_no):
    if not value.startswith('"'):
        raise ValueError(f"line {line_no}: expected quoted string")
    out = []
    i = 1
    escapes = {"\\": "\\", '"': '"', "n": "\n", "t": "\t"}
    while i < len(value):
        ch = value[i]
        if ch == '"':
            if i != len(value) - 1:
                raise ValueError(f"line {line_no}: trailing characters after string")
            return "".join(out)
        if ch == "\\":
            i += 1
            if i >= len(value):
                raise ValueError(f"line {line_no}: unterminated escape")
            esc = value[i]
            if esc not in escapes:
                raise ValueError(f"line {line_no}: unsupported escape \\{esc}")
            out.append(escapes[esc])
        else:
            out.append(ch)
        i += 1
    raise ValueError(f"line {line_no}: unterminated string")


def _parse_port(value, line_no):
    if not re.fullmatch(r"[0-9]+", value):
        raise ValueError(f"line {line_no}: invalid port")
    port = int(value)
    if not 1 <= port <= 65535:
        raise ValueError(f"line {line_no}: port out of range")
    return port


def _validate_bind(value, context):
    if not isinstance(value, str) or not value:
        raise ValueError(f"{context}: bind must be a non-empty string")
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value):
        raise ValueError(f"{context}: bind contains whitespace or control characters")
    return value


def _validate_socket_path(value, context):
    if not isinstance(value, str) or not value:
        raise ValueError(f"{context}: control socket must be a non-empty string")
    if any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value):
        raise ValueError(f"{context}: control socket contains control characters")
    return value


def load_web_settings(path):
    """Load the web-relevant subset of the lto_charm TOML config.

    Returns a dict with ``control_socket``, ``bind`` and ``port`` keys,
    defaulting any omitted keys. Raises FileNotFoundError when the file is
    missing and ValueError on malformed relevant lines.
    """
    result = dict(DEFAULT_SETTINGS)
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()

    section = None
    for line_no, raw_line in enumerate(text.splitlines(), 1):
        line = _strip_comment(raw_line).strip()
        if not line:
            continue
        if line.startswith("["):
            if not line.endswith("]"):
                raise ValueError(f"line {line_no}: malformed section header")
            section = line[1:-1].strip()
            continue

        if section not in ("paths", "web"):
            # Ignore keys and lines in unrelated sections.
            continue

        if "=" not in line:
            raise ValueError(f"line {line_no}: expected key = value")
        key, _, raw_value = line.partition("=")
        key = key.strip()
        value = raw_value.strip()
        if not key:
            raise ValueError(f"line {line_no}: empty key")

        if section == "paths" and key == "control_socket":
            parsed = _parse_quoted_string(value, line_no)
            result["control_socket"] = _validate_socket_path(
                parsed, f"line {line_no}"
            )
        elif section == "web" and key == "bind":
            parsed = _parse_quoted_string(value, line_no)
            result["bind"] = _validate_bind(parsed, f"line {line_no}")
        elif section == "web" and key == "port":
            result["port"] = _parse_port(value, line_no)
        # Other keys in these sections are intentionally ignored.

    return result


def _coalesce(*values):
    for value in values:
        if value is not None:
            return value
    return None


def _validate_override_port(value):
    if isinstance(value, bool):
        raise ValueError("port must be an integer")
    if isinstance(value, int):
        port = value
    else:
        text = str(value).strip()
        if not re.fullmatch(r"[0-9]+", text):
            raise ValueError("port must be an integer")
        port = int(text)
    if not 0 <= port <= 65535:
        raise ValueError("port out of range")
    return port


def resolve_settings(args=None, config_path=None):
    """Resolve CLI arguments, config values and defaults into Settings."""
    explicit_config = config_path is not None
    cfg_path = os.fspath(config_path) if config_path is not None else None
    socket_override = None
    bind_override = None
    port_override = None

    if args is not None:
        if isinstance(args, (str, os.PathLike)):
            cfg_path = os.fspath(args)
            explicit_config = True
        elif isinstance(args, dict):
            cfg_attr = args.get("config", args.get("config_path"))
            if cfg_attr is not None:
                cfg_path = cfg_attr
                explicit_config = True
            socket_override = _coalesce(
                args.get("socket"), args.get("socket_path"), args.get("control_socket")
            )
            bind_override = args.get("bind")
            port_override = args.get("port")
        else:
            cfg_attr = getattr(args, "config", None)
            if cfg_attr is not None:
                cfg_path = cfg_attr
                explicit_config = True
            socket_override = _coalesce(
                getattr(args, "socket", None),
                getattr(args, "socket_path", None),
                getattr(args, "control_socket", None),
            )
            bind_override = getattr(args, "bind", None)
            port_override = getattr(args, "port", None)

    if cfg_path is None:
        cfg_path = DEFAULT_CONFIG_PATH

    if explicit_config:
        values = load_web_settings(cfg_path)
    else:
        try:
            values = load_web_settings(cfg_path)
        except FileNotFoundError:
            values = dict(DEFAULT_SETTINGS)

    socket_path = values.get("control_socket", DEFAULT_SOCKET)
    bind = values.get("bind", DEFAULT_BIND)
    port = values.get("port", DEFAULT_PORT)

    if socket_override is not None:
        socket_path = _validate_socket_path(str(socket_override), "override")
    if bind_override is not None:
        bind = _validate_bind(str(bind_override), "override")
    if port_override is not None:
        port = _validate_override_port(port_override)

    return Settings(socket_path=socket_path, bind=bind, port=port)


def _sanitize_error(exc):
    detail = str(exc)
    detail = "".join(
        ch if 0x20 <= ord(ch) < 0x7F else " " for ch in detail
    )
    detail = " ".join(detail.split())
    if not detail:
        detail = exc.__class__.__name__
    if len(detail) > 200:
        detail = detail[:200]
    return detail


def fetch_status(socket_path, timeout=2.0):
    """Fetch status JSON from the daemon control socket.

    Never raises for daemon/socket/parsing failures; returns an ``ok: false``
    dict with a sanitized error message instead.
    """
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(os.fspath(socket_path))
            sock.sendall(b"status json\n")
            chunks = []
            total = 0
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                newline = chunk.find(b"\n")
                if newline != -1:
                    piece = chunk[:newline]
                    total += len(piece)
                    if total > MAX_RESPONSE_BYTES:
                        raise ValueError("response too large")
                    chunks.append(piece)
                    break
                total += len(chunk)
                if total > MAX_RESPONSE_BYTES:
                    raise ValueError("response too large")
                chunks.append(chunk)
        raw = b"".join(chunks)
        if len(raw) > MAX_RESPONSE_BYTES:
            raise ValueError("response too large")
        text = raw.decode("utf-8").strip()
        if not text:
            raise ValueError("empty response")
        data = json.loads(text)
        if not isinstance(data, dict):
            raise ValueError("response is not a JSON object")
        return data
    except Exception as exc:  # noqa: BLE001 - any failure is daemon unavailable
        return {"ok": False, "error": "daemon unavailable: " + _sanitize_error(exc)}


def format_bytes(n):
    """Format a byte count deterministically with binary units."""
    if isinstance(n, bool) or not isinstance(n, (int, float)):
        return "-"
    if n < 0:
        return "-" + format_bytes(-n)
    if n < 1024:
        if isinstance(n, float) and not n.is_integer():
            return f"{n:.1f} B"
        return f"{int(n)} B"
    value = float(n)
    unit_index = 0
    while value >= 1024.0 and unit_index < len(_UNIT_NAMES) - 1:
        value /= 1024.0
        unit_index += 1
    return f"{value:.1f} {_UNIT_NAMES[unit_index]}"


def _as_dict(value):
    return value if isinstance(value, dict) else {}


def _as_list(value):
    return value if isinstance(value, list) else []


def _pick(mapping, *keys):
    for key in keys:
        if key in mapping and mapping[key] is not None:
            return mapping[key]
    return None


def _esc(value):
    if value is None:
        return "-"
    return html.escape(str(value), quote=True)


def _esc_bool(value):
    if value is None:
        return "-"
    if isinstance(value, bool):
        return "true" if value else "false"
    return _esc(value)


def _esc_bytes(value):
    if value is None:
        return "-"
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return html.escape(format_bytes(value), quote=True)
    return _esc(value)


def _esc_percent(value):
    if value is None:
        return "-"
    if isinstance(value, bool):
        return _esc_bool(value)
    return html.escape(f"{value}%", quote=True)


def _is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _dl(pairs):
    items = "".join(
        f"<dt>{html.escape(label, quote=True)}</dt><dd>{value_html}</dd>"
        for label, value_html in pairs
    )
    return f"<dl>{items}</dl>"


def _table(headers, rows, empty_text="none"):
    head = "".join(
        f"<th>{html.escape(str(header), quote=True)}</th>" for header in headers
    )
    body = []
    for row in rows:
        cells = "".join(f"<td>{cell}</td>" for cell in row)
        body.append(f"<tr>{cells}</tr>")
    if not body:
        body.append(
            f'<tr><td colspan="{len(headers)}">'
            f"{html.escape(empty_text, quote=True)}</td></tr>"
        )
    return (
        f"<table><thead><tr>{head}</tr></thead>"
        f"<tbody>{''.join(body)}</tbody></table>"
    )


def render_dashboard(status, error=None):
    """Render the full dashboard HTML document from a status dict."""
    if not isinstance(status, dict):
        status = {}

    banner_html = ""
    if error or status.get("ok") is False:
        message = error
        if message is None or message == "":
            message = status.get("error")
        if message is None or message == "":
            message = "daemon unavailable"
        banner_html = (
            '<div class="error-banner" role="alert">'
            "<strong>Error:</strong> "
            f"{html.escape(str(message), quote=True)}</div>"
        )

    is_ok = status.get("ok") is True
    health = "ok" if (is_ok and not error) else "unavailable"

    uptime = "-"
    now_ns = status.get("now_ns")
    started_ns = status.get("started_ns")
    if _is_number(now_ns) and _is_number(started_ns):
        seconds = max(0.0, (now_ns - started_ns) / 1_000_000_000.0)
        uptime = f"{seconds:.1f}s"

    health_dl = _dl(
        [
            ("Status", _esc(health)),
            ("Paused", _esc_bool(status.get("paused"))),
            ("Uptime", _esc(uptime)),
        ]
    )

    staging = _as_dict(status.get("staging"))
    staging_used = _pick(staging, "used_bytes", "used")
    staging_capacity = _pick(staging, "capacity_bytes", "capacity")
    staging_high = _pick(staging, "high_watermark_bytes", "high")
    staging_low = _pick(staging, "low_watermark_bytes", "low")
    staging_percent = _pick(staging, "used_percent", "percent")
    staging_html = _dl(
        [
            ("Used", _esc_bytes(staging_used)),
            ("Capacity", _esc_bytes(staging_capacity)),
            ("High watermark", _esc_bytes(staging_high)),
            ("Low watermark", _esc_bytes(staging_low)),
            ("Used percent", _esc_percent(staging_percent)),
        ]
    )

    capacity = _as_dict(status.get("capacity"))
    capacity_html = _dl(
        [
            ("Live", _esc_bytes(capacity.get("live_bytes"))),
            ("Dead", _esc_bytes(capacity.get("dead_bytes"))),
            ("Used", _esc_bytes(capacity.get("used_bytes"))),
            ("Capacity", _esc_bytes(capacity.get("capacity_bytes"))),
            ("Usable tapes", _esc(capacity.get("usable_tapes"))),
        ]
    )

    drive = _as_dict(status.get("drive"))
    loaded_slot = drive.get("loaded_slot")
    loaded_barcode = drive.get("loaded_barcode")
    if loaded_slot is None and (loaded_barcode is None or loaded_barcode == ""):
        drive_html = '<p class="empty">empty</p>'
    else:
        drive_html = _dl(
            [
                ("Loaded slot", _esc(loaded_slot)),
                ("Loaded barcode", _esc(loaded_barcode)),
            ]
        )

    slot_rows = []
    for item in _as_list(status.get("slots")):
        slot = _as_dict(item)
        slot_rows.append(
            [
                _esc(slot.get("slot")),
                _esc(slot.get("barcode")),
                _esc_bool(slot.get("present")),
                _esc(slot.get("tape_state")),
            ]
        )
    slots_html = _table(
        ["Slot", "Barcode", "Present", "Tape state"], slot_rows
    )

    tape_rows = []
    for item in _as_list(status.get("tapes")):
        tape = _as_dict(item)
        tape_rows.append(
            [
                _esc(tape.get("id")),
                _esc(tape.get("barcode")),
                _esc(tape.get("state")),
                _esc(tape.get("slot")),
                _esc_bytes(tape.get("capacity_bytes")),
                _esc_bytes(tape.get("used_bytes")),
                _esc_bytes(tape.get("live_bytes")),
                _esc_bytes(tape.get("dead_bytes")),
                _esc(tape.get("next_seq")),
            ]
        )
    tapes_html = _table(
        [
            "ID",
            "Barcode",
            "State",
            "Slot",
            "Capacity",
            "Used",
            "Live",
            "Dead",
            "Next seq",
        ],
        tape_rows,
    )

    jobs = _as_dict(status.get("jobs"))
    jobs_summary = (
        f"<p>Pending: {_esc(jobs.get('pending'))} "
        f"&middot; Running: {_esc(jobs.get('running'))}</p>"
    )
    job_rows = []
    for item in _as_list(jobs.get("current")):
        job = _as_dict(item)
        job_rows.append(
            [
                _esc(job.get("id")),
                _esc(job.get("kind")),
                _esc(job.get("state")),
                _esc(job.get("target_id")),
                _esc(job.get("attempts")),
                _esc(job.get("last_error")),
            ]
        )
    jobs_html = jobs_summary + _table(
        ["ID", "Kind", "State", "Target", "Attempts", "Last error"],
        job_rows,
    )

    error_rows = []
    for item in _as_list(status.get("errors")):
        entry = _as_dict(item)
        error_rows.append(
            [
                _esc(entry.get("job_id")),
                _esc(entry.get("kind")),
                _esc(entry.get("last_error")),
                _esc(entry.get("updated_ns")),
            ]
        )
    errors_html = _table(
        ["Job ID", "Kind", "Last error", "Updated (ns)"], error_rows
    )

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta http-equiv="refresh" content="10">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>lto_charm dashboard</title>
<style>
body {{ font-family: system-ui, sans-serif; margin: 0; padding: 1.5rem; background: #f5f6f7; color: #1b1f23; }}
main {{ max-width: 1100px; margin: 0 auto; }}
h1 {{ margin-top: 0; }}
h2 {{ margin-bottom: 0.5rem; }}
section {{ background: #fff; border: 1px solid #d0d7de; border-radius: 6px; padding: 1rem; margin-bottom: 1rem; }}
dl {{ display: grid; grid-template-columns: max-content 1fr; gap: 0.25rem 1rem; margin: 0; }}
dt {{ font-weight: 600; }}
dd {{ margin: 0; }}
table {{ border-collapse: collapse; width: 100%; margin-top: 0.5rem; }}
th, td {{ border: 1px solid #d0d7de; padding: 0.35rem 0.5rem; text-align: left; }}
th {{ background: #eef1f4; }}
.error-banner {{ background: #ffebe9; border: 1px solid #cf222e; color: #82071e; padding: 0.75rem 1rem; border-radius: 6px; margin-bottom: 1rem; }}
.empty {{ color: #57606a; font-style: italic; }}
</style>
</head>
<body>
<main>
<h1>lto_charm dashboard</h1>
{banner_html}
<section id="health"><h2>Daemon health</h2>{health_dl}</section>
<section id="staging"><h2>Staging usage</h2>{staging_html}</section>
<section id="capacity"><h2>Capacity</h2>{capacity_html}</section>
<section id="drive"><h2>Drive</h2>{drive_html}</section>
<section id="slots"><h2>Slots</h2>{slots_html}</section>
<section id="tapes"><h2>Tapes</h2>{tapes_html}</section>
<section id="jobs"><h2>Jobs</h2>{jobs_html}</section>
<section id="errors"><h2>Recent errors</h2>{errors_html}</section>
</main>
</body>
</html>
"""


def _settings_get(settings, name, default=None):
    if isinstance(settings, dict):
        return settings.get(name, default)
    return getattr(settings, name, default)


class DashboardHandler(BaseHTTPRequestHandler):
    socket_path = DEFAULT_SOCKET
    server_version = "ltocharm-web/1.0"
    sys_version = ""
    protocol_version = "HTTP/1.0"

    def log_message(self, format, *args):  # noqa: A002 - stdlib signature
        # Quiet by design: no request logging to stdout/stderr.
        return

    def _path_only(self):
        return (self.path or "/").split("?", 1)[0]

    def _send(self, code, content_type, body, extra_headers=None, head=False):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for name, value in extra_headers.items():
                self.send_header(name, value)
        self.end_headers()
        if not head and body:
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def _handle_read(self, head=False):
        path = self._path_only()
        if path == "/":
            status = fetch_status(self.socket_path)
            body = render_dashboard(status).encode("utf-8")
            self._send(200, "text/html; charset=utf-8", body, head=head)
        elif path == "/api/status":
            status = fetch_status(self.socket_path)
            body = json.dumps(status, ensure_ascii=False).encode("utf-8")
            code = 200 if status.get("ok") is True else 503
            self._send(code, "application/json", body, head=head)
        else:
            self._send(
                404, "text/plain; charset=utf-8", "not found\n", head=head
            )

    def do_GET(self):
        self._handle_read(head=False)

    def do_HEAD(self):
        self._handle_read(head=True)

    def _method_not_allowed(self):
        self._send(
            405,
            "text/plain; charset=utf-8",
            "method not allowed\n",
            extra_headers={"Allow": "GET, HEAD"},
        )

    def do_POST(self):
        self._method_not_allowed()

    def do_PUT(self):
        self._method_not_allowed()

    def do_DELETE(self):
        self._method_not_allowed()

    def do_PATCH(self):
        self._method_not_allowed()

    def do_OPTIONS(self):
        self._method_not_allowed()

    def __getattr__(self, name):
        if name.startswith("do_"):
            return self._method_not_allowed
        raise AttributeError(name)


def make_handler(socket_path):
    """Return a handler class bound to the given control socket path."""
    return type(
        "ConfiguredDashboardHandler",
        (DashboardHandler,),
        {"socket_path": os.fspath(socket_path)},
    )


def create_server(settings):
    """Create (but do not start) the dashboard ThreadingHTTPServer."""
    bind = _coalesce(
        _settings_get(settings, "bind"),
        _settings_get(settings, "web_bind"),
        DEFAULT_BIND,
    )
    port = _coalesce(
        _settings_get(settings, "port"),
        _settings_get(settings, "web_port"),
        DEFAULT_PORT,
    )
    socket_path = _coalesce(
        _settings_get(settings, "socket_path"),
        _settings_get(settings, "socket"),
        _settings_get(settings, "control_socket"),
        DEFAULT_SOCKET,
    )

    handler = make_handler(socket_path)
    family = socket.AF_INET6 if ":" in str(bind) else socket.AF_INET

    class DashboardHTTPServer(ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True
        address_family = family

    return DashboardHTTPServer((bind, int(port)), handler)


def build_arg_parser():
    parser = argparse.ArgumentParser(
        prog="ltocharm_web.py",
        description="Read-only lto_charm web dashboard",
    )
    parser.add_argument(
        "--config",
        metavar="PATH",
        default=None,
        help=(
            "Path to config file "
            f"(default: {DEFAULT_CONFIG_PATH}; missing default uses built-in defaults)"
        ),
    )
    parser.add_argument(
        "--socket",
        metavar="PATH",
        default=None,
        help=f"Daemon control socket path (default: {DEFAULT_SOCKET})",
    )
    parser.add_argument(
        "--bind",
        metavar="ADDR",
        default=None,
        help=f"Bind address (default: {DEFAULT_BIND})",
    )
    parser.add_argument(
        "--port",
        metavar="INT",
        type=int,
        default=None,
        help=f"Listen port (default: {DEFAULT_PORT})",
    )
    return parser


def main(argv=None):
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    try:
        settings = resolve_settings(args)
    except FileNotFoundError as exc:
        parser.error(f"config file not found: {exc}")
    except ValueError as exc:
        parser.error(f"invalid configuration: {exc}")
    except OSError as exc:
        parser.error(f"cannot read config: {exc}")

    try:
        server = create_server(settings)
    except (OSError, ValueError) as exc:
        parser.error(
            f"cannot listen on {settings.bind}:{settings.port}: {exc}"
        )

    interrupted = False
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        interrupted = True
    finally:
        if interrupted:
            shutdown = getattr(server, "shutdown", None)
            if callable(shutdown):
                try:
                    shutdown()
                except Exception:
                    pass
        close = getattr(server, "server_close", None)
        if callable(close):
            close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
