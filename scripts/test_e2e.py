#!/usr/bin/env python3
import base64
import json
import os
import socket
import subprocess
import tempfile
import threading


class MockDirectServer:
    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.hits = 0
        self.stop_event = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        self.sock.settimeout(0.2)
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                data = conn.recv(1024)
                if data.startswith(b"PING_DIRECT"):
                    self.hits += 1
                    conn.sendall(b"PONG_DIRECT\n")

    def close(self):
        self.stop_event.set()
        self.sock.close()


class MockProxyServer:
    def __init__(self, mode, username="", password=""):
        self.mode = mode  # "socks5" or "http"
        self.username = username
        self.password = password
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.requests = []
        self.stop_event = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _recv_exact(self, conn, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = conn.recv(n - len(buf))
            if not chunk:
                raise EOFError("unexpected EOF")
            buf.extend(chunk)
        return bytes(buf)

    def _handle_socks5(self, conn):
        ver, nmethods = self._recv_exact(conn, 2)
        assert ver == 5
        methods = self._recv_exact(conn, nmethods)
        if self.username:
            assert 2 in methods
            conn.sendall(b"\x05\x02")
            aver, ulen = self._recv_exact(conn, 2)
            assert aver == 1
            user = self._recv_exact(conn, ulen).decode()
            plen = self._recv_exact(conn, 1)[0]
            pwd = self._recv_exact(conn, plen).decode()
            if user == self.username and pwd == self.password:
                conn.sendall(b"\x01\x00")
            else:
                conn.sendall(b"\x01\x01")
                return
        else:
            assert 0 in methods
            conn.sendall(b"\x05\x00")

        ver, cmd, rsv, atyp = self._recv_exact(conn, 4)
        assert ver == 5 and cmd == 1 and atyp == 3, f"unexpected socks5 header: {ver},{cmd},{atyp}"
        dlen = self._recv_exact(conn, 1)[0]
        domain = self._recv_exact(conn, dlen).decode()
        port = int.from_bytes(self._recv_exact(conn, 2), "big")
        self.requests.append((domain, port))
        conn.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")

        payload = conn.recv(1024)
        assert payload == b"PING_PROXY\n", f"bad payload: {payload}"
        conn.sendall(b"PONG_PROXY\n")

    def _handle_http(self, conn):
        raw = bytearray()
        while b"\r\n\r\n" not in raw:
            ch = conn.recv(1)
            if not ch:
                return
            raw.extend(ch)
        text = raw.decode()
        lines = text.split("\r\n")
        parts = lines[0].split()
        assert parts[0] == "CONNECT", f"expected CONNECT, got {lines[0]}"
        target = parts[1]
        host, port_s = target.rsplit(":", 1)
        if self.username:
            expected = base64.b64encode(f"{self.username}:{self.password}".encode()).decode()
            auth_ok = any(
                line.lower().startswith("proxy-authorization:") and expected in line
                for line in lines[1:]
            )
            if not auth_ok:
                conn.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
                return
        self.requests.append((host, int(port_s)))
        conn.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")

        payload = conn.recv(1024)
        assert payload == b"PING_PROXY\n", f"bad payload: {payload}"
        conn.sendall(b"PONG_PROXY\n")

    def _serve(self):
        self.sock.settimeout(0.2)
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                if self.mode == "socks5":
                    self._handle_socks5(conn)
                else:
                    self._handle_http(conn)

    def close(self):
        self.stop_event.set()
        self.sock.close()


def run_case(root, dylib_path, test_bin, mode, username="", password=""):
    print(f"=== Running E2E case: mode={mode}, auth={'yes' if username else 'no'} ===")
    direct = MockDirectServer()
    proxy = MockProxyServer(mode, username, password)
    try:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = os.path.join(tmp, "config.json")
            log_path = os.path.join(tmp, "proxy.log")
            shm_path = os.path.join(tmp, "fakeip.shm")
            with open(cfg_path, "w") as f:
                json.dump({
                    "enabled": True,
                    "type": mode,
                    "host": "127.0.0.1",
                    "port": proxy.port,
                    "username": username,
                    "password": password,
                    "fakeIpEnabled": True,
                    "timeoutMs": 5000,
                    "bypassDomains": ["localhost"]
                }, f)

            env = os.environ.copy()
            env["DYLD_INSERT_LIBRARIES"] = dylib_path
            env["AGPROXY_CONFIG_PATH"] = cfg_path
            env["AGPROXY_LOG_PATH"] = log_path
            env["AGPROXY_FAKEIP_PATH"] = shm_path

            res = subprocess.run(
                [test_bin, "e2e-test.googleapis.invalid", "443", str(direct.port)],
                env=env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            if res.returncode != 0:
                print(res.stdout)
                print(res.stderr)
                raise AssertionError(f"test_dylib exited with {res.returncode}")

            assert proxy.requests == [("e2e-test.googleapis.invalid", 443)], (
                f"unexpected proxy requests: {proxy.requests}"
            )
            assert direct.hits == 1, f"expected direct loopback hit=1, got {direct.hits}"

            with open(log_path) as f:
                lines = [json.loads(line) for line in f if line.strip()]
            assert len(lines) >= 1, "expected at least 1 JSONL log line"
            entry = lines[0]
            assert entry["ok"] is True
            assert entry["action"] == "PROXY"
            assert entry["target"] == "e2e-test.googleapis.invalid:443"
            assert entry["proto"] == ("SOCKS5" if mode == "socks5" else "HTTP")
            print(f"PASS: mode={mode}, auth={'yes' if username else 'no'}, log={entry}")
    finally:
        proxy.close()
        direct.close()


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    build_dir = os.path.join(root, "build")
    os.makedirs(build_dir, exist_ok=True)
    dylib_path = os.path.join(build_dir, "libantigravity_proxy.dylib")
    test_bin = os.path.join(build_dir, "test_dylib")
    entitlements = os.path.join(root, "resources", "runtime-entitlements.plist")

    subprocess.run(
        ["clang", "-arch", "arm64", "-O2", "-Wall", "-Wextra", "-Werror",
         "-o", test_bin, os.path.join(root, "dylib", "test_dylib.c")],
        check=True,
    )
    subprocess.run(
        ["codesign", "--force", "--sign", "-", "--entitlements", entitlements,
         "--timestamp=none", test_bin],
        check=True,
    )

    run_case(root, dylib_path, test_bin, "socks5")
    run_case(root, dylib_path, test_bin, "socks5", "alice", "s3cr3t")
    run_case(root, dylib_path, test_bin, "http")
    run_case(root, dylib_path, test_bin, "http", "bob", "p@ssw0rd")
    print("ALL 4 E2E TESTS PASSED")


if __name__ == "__main__":
    main()
