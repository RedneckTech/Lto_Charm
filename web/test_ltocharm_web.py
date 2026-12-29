#!/usr/bin/env python3
"""Tests for the read-only lto_charm web dashboard."""

import argparse
import contextlib
import io
import json
import os
import shutil
import socket
import tempfile
import threading
import unittest
import unittest.mock
import urllib.error
import urllib.request

import ltocharm_web


def fixture_status():
    return {
        "ok": True,
        "now_ns": 1_000_000_000_000,
        "started_ns": 999_000_000_000,
        "paused": False,
        "maintenance_interval_ms": 5000,
        "staging": {
            "used_bytes": 1048576,
            "capacity_bytes": 10485760,
            "high_watermark_bytes": 8388608,
            "low_watermark_bytes": 6291456,
            "used_percent": 10,
        },
        "drive": {
            "loaded_slot": 1,
            "loaded_barcode": "T1",
        },
        "capacity": {
            "live_bytes": 1048576,
            "dead_bytes": 0,
            "used_bytes": 1048576,
            "capacity_bytes": 10485760,
            "usable_tapes": 1,
        },
        "slots": [
            {
                "slot": 1,
                "present": True,
                "barcode": "<script>alert(1)</script>",
                "tape_state": "blank",
            },
            {
                "slot": 2,
                "present": False,
                "barcode": None,
                "tape_state": None,
            },
        ],
        "tapes": [
            {
                "id": 1,
                "barcode": "T1",
                "state": "blank",
                "slot": 1,
                "capacity_bytes": 10485760,
                "used_bytes": 1048576,
                "live_bytes": 1048576,
                "dead_bytes": 0,
                "next_seq": 2,
            },
            {
                "id": 2,
                "barcode": "T2",
                "state": "offline",
                "slot": None,
                "capacity_bytes": 10485760,
                "used_bytes": 0,
                "live_bytes": 0,
                "dead_bytes": 0,
                "next_seq": 1,
            },
        ],
        "jobs": {
            "pending": 1,
            "running": 0,
            "current": [
                {
                    "id": 7,
                    "kind": "seal_pressure",
                    "state": "pending",
                    "target_id": None,
                    "attempts": 0,
                    "last_error": None,
                }
            ],
        },
        "errors": [
            {
                "job_id": 6,
                "kind": "tape_init",
                "last_error": "TapeNotFound",
                "updated_ns": 123,
            }
        ],
    }


class FakeDaemon:
    """Minimal Unix-socket server answering one-line status requests."""

    def __init__(self, response_obj):
        self.dir = tempfile.mkdtemp(prefix="lcw-", dir="/tmp")
        self.socket_path = os.path.join(self.dir, "c.sock")
        self.response = (json.dumps(response_obj) + "\n").encode("utf-8")
        self.stop_event = threading.Event()
        self.requests = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.socket_path)
        self.sock.listen(16)
        self.sock.settimeout(0.05)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(1.0)
                data = b""
                try:
                    while not data.endswith(b"\n") and len(data) < 4096:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        data += chunk
                    self.requests.append(data)
                    conn.sendall(self.response)
                except OSError:
                    pass

    def close(self):
        self.stop_event.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=2.0)
        try:
            if os.path.exists(self.socket_path):
                os.unlink(self.socket_path)
        except OSError:
            pass
        shutil.rmtree(self.dir, ignore_errors=True)


@contextlib.contextmanager
def running_http_server(socket_path):
    settings = ltocharm_web.Settings(
        socket_path=socket_path, bind="127.0.0.1", port=0
    )
    server = ltocharm_web.create_server(settings)
    port = server.server_address[1]
    thread = threading.Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True
    )
    thread.start()
    try:
        yield f"http://127.0.0.1:{port}"
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2.0)


def http_request(url, method="GET", data=None):
    req = urllib.request.Request(url, data=data, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as exc:
        try:
            body = exc.read()
            return exc.code, dict(exc.headers), body
        finally:
            exc.close()


class FormatBytesTests(unittest.TestCase):
    def test_format_bytes(self):
        self.assertEqual(ltocharm_web.format_bytes(0), "0 B")
        self.assertEqual(ltocharm_web.format_bytes(1), "1 B")
        self.assertEqual(ltocharm_web.format_bytes(999), "999 B")
        self.assertEqual(ltocharm_web.format_bytes(1023), "1023 B")
        self.assertEqual(ltocharm_web.format_bytes(1024), "1.0 KiB")
        self.assertEqual(ltocharm_web.format_bytes(1536), "1.5 KiB")
        self.assertEqual(ltocharm_web.format_bytes(1048576), "1.0 MiB")
        self.assertEqual(ltocharm_web.format_bytes(10485760), "10.0 MiB")
        self.assertEqual(ltocharm_web.format_bytes(1073741824), "1.0 GiB")
        self.assertEqual(ltocharm_web.format_bytes(1099511627776), "1.0 TiB")


class RenderDashboardTests(unittest.TestCase):
    def test_render_dashboard_contains_sections_and_escapes(self):
        html = ltocharm_web.render_dashboard(fixture_status())
        self.assertIn("<!DOCTYPE html>", html)
        self.assertIn('charset="utf-8"', html)
        self.assertIn('http-equiv="refresh" content="10"', html)
        self.assertIn("<title>lto_charm dashboard</title>", html)
        for needle in (
            "lto_charm",
            "T1",
            "seal_pressure",
            "TapeNotFound",
            "tape_init",
            "1.0 MiB",
            "10.0 MiB",
            "10%",
            "1.0s",
        ):
            self.assertIn(needle, html)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", html)
        self.assertNotIn("<script>alert", html)
        self.assertIn("blank", html)
        self.assertIn("T2", html)
        self.assertIn("offline", html)
        self.assertIn("empty", ltocharm_web.render_dashboard({}))

    def test_render_dashboard_error_banner_is_escaped(self):
        status = fixture_status()
        html = ltocharm_web.render_dashboard(status, error="<b>boom</b>")
        self.assertIn("&lt;b&gt;boom&lt;/b&gt;", html)
        self.assertNotIn("<b>boom</b>", html)
        self.assertIn("unavailable", html)
        status_bad = dict(status, ok=False, error="daemon unavailable: <boom>")
        html2 = ltocharm_web.render_dashboard(status_bad)
        self.assertIn("&lt;boom&gt;", html2)
        self.assertIn("unavailable", html2)

    def test_render_dashboard_malformed_status_does_not_crash(self):
        for status in (
            {},
            {"ok": True},
            {
                "ok": True,
                "staging": None,
                "drive": "bad",
                "capacity": 42,
                "slots": "not a list",
                "tapes": [None, 5, {}],
                "jobs": None,
                "errors": {"nope": True},
            },
            {"ok": True, "slots": [{"slot": None, "barcode": None}], "errors": [None]},
        ):
            html = ltocharm_web.render_dashboard(status)
            self.assertIsInstance(html, str)
            self.assertIn("lto_charm dashboard", html)
            self.assertIn("-", html)


class HttpServerTests(unittest.TestCase):
    def test_fetch_status_roundtrip(self):
        fixture = fixture_status()
        daemon = FakeDaemon(fixture)
        try:
            result = ltocharm_web.fetch_status(daemon.socket_path)
        finally:
            daemon.close()
        self.assertEqual(result, fixture)
        self.assertEqual(daemon.requests[0], b"status json\n")

    def test_http_endpoints_with_fake_daemon(self):
        fixture = fixture_status()
        daemon = FakeDaemon(fixture)
        try:
            with running_http_server(daemon.socket_path) as base:
                code, headers, body = http_request(base + "/")
                self.assertEqual(code, 200)
                self.assertEqual(headers.get("Content-Type"), "text/html; charset=utf-8")
                text = body.decode("utf-8")
                self.assertIn("lto_charm", text)
                self.assertIn("T1", text)
                self.assertIn("seal_pressure", text)
                self.assertIn("TapeNotFound", text)
                self.assertIn("&lt;script&gt;", text)

                code, headers, body = http_request(base + "/api/status")
                self.assertEqual(code, 200)
                self.assertEqual(headers.get("Content-Type"), "application/json")
                self.assertEqual(json.loads(body.decode("utf-8")), fixture)

                code, _, _ = http_request(base + "/", method="POST", data=b"")
                self.assertEqual(code, 405)
                code, _, _ = http_request(base + "/", method="PUT", data=b"")
                self.assertEqual(code, 405)
                code, _, _ = http_request(base + "/", method="DELETE")
                self.assertEqual(code, 405)

                code, _, _ = http_request(base + "/nope")
                self.assertEqual(code, 404)

                code, headers, body = http_request(base + "/", method="HEAD")
                self.assertEqual(code, 200)
                self.assertEqual(body, b"")
        finally:
            daemon.close()

    def test_daemon_unavailable_renders_error(self):
        missing = "/tmp/lcw-missing-%d.sock" % os.getpid()
        try:
            if os.path.exists(missing):
                os.unlink(missing)
        except OSError:
            pass
        result = ltocharm_web.fetch_status(missing)
        self.assertIs(result.get("ok"), False)
        self.assertIn("unavailable", result.get("error", ""))

        with running_http_server(missing) as base:
            code, headers, body = http_request(base + "/api/status")
            self.assertEqual(code, 503)
            self.assertEqual(headers.get("Content-Type"), "application/json")
            payload = json.loads(body.decode("utf-8"))
            self.assertIs(payload.get("ok"), False)
            self.assertIn("unavailable", payload.get("error", ""))

            code, headers, body = http_request(base + "/")
            self.assertEqual(code, 200)
            self.assertEqual(headers.get("Content-Type"), "text/html; charset=utf-8")
            self.assertIn("unavailable", body.decode("utf-8"))


class ConfigAndSettingsTests(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.mkdtemp(prefix="lcw-cfg-", dir="/tmp")

    def tearDown(self):
        shutil.rmtree(self.tmpdir, ignore_errors=True)

    def _write(self, name, text):
        path = os.path.join(self.tmpdir, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def test_config_and_settings(self):
        cfg = self._write(
            "config.toml",
            """
# full-ish config
[paths]
mount_point = "/srv/lto_charm"
control_socket = "/tmp/from-config.sock" # inline comment
[web]
bind = "127.0.0.2"
port = 9090
[other]
port = not-a-number
ignored garbage line
""",
        )
        loaded = ltocharm_web.load_web_settings(cfg)
        self.assertEqual(loaded["control_socket"], "/tmp/from-config.sock")
        self.assertEqual(loaded["bind"], "127.0.0.2")
        self.assertEqual(loaded["port"], 9090)

        ns = argparse.Namespace(config=cfg, socket=None, bind=None, port=None)
        settings = ltocharm_web.resolve_settings(ns)
        self.assertEqual(settings.socket_path, "/tmp/from-config.sock")
        self.assertEqual(settings.bind, "127.0.0.2")
        self.assertEqual(settings.port, 9090)

        # Explicit overrides win over config values.
        ns = argparse.Namespace(
            config=cfg, socket="/tmp/override.sock", bind="0.0.0.0", port=1234
        )
        settings = ltocharm_web.resolve_settings(ns)
        self.assertEqual(settings.socket_path, "/tmp/override.sock")
        self.assertEqual(settings.bind, "0.0.0.0")
        self.assertEqual(settings.port, 1234)

        # Empty config file yields defaults.
        empty = self._write("empty.toml", "# nothing here\n")
        ns = argparse.Namespace(config=empty, socket=None, bind=None, port=None)
        settings = ltocharm_web.resolve_settings(ns)
        self.assertEqual(settings.socket_path, "/run/lto_charm/control.sock")
        self.assertEqual(settings.bind, "127.0.0.1")
        self.assertEqual(settings.port, 8080)

        # Missing default config path falls back to built-in defaults.
        missing = os.path.join(self.tmpdir, "does-not-exist.toml")
        old_default = ltocharm_web.DEFAULT_CONFIG_PATH
        try:
            ltocharm_web.DEFAULT_CONFIG_PATH = missing
            settings = ltocharm_web.resolve_settings()
        finally:
            ltocharm_web.DEFAULT_CONFIG_PATH = old_default
        self.assertEqual(settings.socket_path, "/run/lto_charm/control.sock")
        self.assertEqual(settings.bind, "127.0.0.1")
        self.assertEqual(settings.port, 8080)

        # Explicit missing config raises FileNotFoundError.
        ns = argparse.Namespace(config=missing, socket=None, bind=None, port=None)
        with self.assertRaises(FileNotFoundError):
            ltocharm_web.resolve_settings(ns)
        with self.assertRaises(FileNotFoundError):
            ltocharm_web.load_web_settings(missing)

        # Malformed relevant lines raise ValueError.
        for body in (
            "[web]\nport = \"8080\"\n",
            "[web]\nport = abc\n",
            "[web]\nport = 70000\n",
            "[web]\nport = -1\n",
            "[web]\nbind = unquoted\n",
            "[web]\nbind = \"\"\n",
            "[paths]\ncontrol_socket = \"\"\n",
            "[paths]\ncontrol_socket = \"bad\\q\"\n",
            "[paths\ncontrol_socket = \"/tmp/x\"\n",
        ):
            bad = self._write("bad.toml", body)
            with self.assertRaises(ValueError, msg=body):
                ltocharm_web.load_web_settings(bad)

    def test_config_defaults_for_absent_keys(self):
        cfg = self._write("partial.toml", "[web]\nport = 8181\n")
        loaded = ltocharm_web.load_web_settings(cfg)
        self.assertEqual(loaded["control_socket"], "/run/lto_charm/control.sock")
        self.assertEqual(loaded["bind"], "127.0.0.1")
        self.assertEqual(loaded["port"], 8181)

    def test_main_explicit_missing_config_exits_2(self):
        missing = os.path.join(self.tmpdir, "missing.toml")
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as ctx:
                ltocharm_web.main(["--config", missing])
        self.assertEqual(ctx.exception.code, 2)
        self.assertIn("error", stderr.getvalue().lower())

    def test_main_invalid_config_port_exits_2(self):
        bad = self._write("bad.toml", "[web]\nport = nope\n")
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as ctx:
                ltocharm_web.main(["--config", bad])
        self.assertEqual(ctx.exception.code, 2)

    def test_main_keyboard_interrupt_closes_server_and_returns_0(self):
        cfg = self._write("ok.toml", "[web]\nport = 8080\n")

        class FakeServer:
            def __init__(self):
                self.closed = False
                self.shutdown_called = False

            def serve_forever(self):
                raise KeyboardInterrupt

            def shutdown(self):
                self.shutdown_called = True

            def server_close(self):
                self.closed = True

        fake = FakeServer()
        with unittest.mock.patch.object(
            ltocharm_web, "create_server", return_value=fake
        ):
            code = ltocharm_web.main(["--config", cfg])
        self.assertEqual(code, 0)
        self.assertTrue(fake.shutdown_called)
        self.assertTrue(fake.closed)


if __name__ == "__main__":
    unittest.main()
