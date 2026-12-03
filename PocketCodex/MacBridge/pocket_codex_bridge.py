#!/usr/bin/env python3
"""SSH stdio <-> a private, persistent Codex Unix WebSocket.

Only this short-lived bridge belongs to the SSH session. The native Codex
app-server is detached and keeps its active turns when the phone disconnects.
No TCP listener, third-party Python package, or login credential is introduced.
"""
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import selectors
import shutil
import socket
import stat
import struct
import subprocess
import sys
import time

MAX_MESSAGE = 16 * 1024 * 1024


def private_directory(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
        raise RuntimeError("The session directory must be a directory owned by your Mac user")
    path.chmod(0o700)
    return path


def connect_socket(path):
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.settimeout(15)
    try:
        client.connect(str(path))
        return client
    except OSError:
        client.close()
        return None


def validate_endpoint(endpoint):
    """Accept direct sockets or Codex's private hashed rendezvous alias."""
    if not endpoint.exists() and not endpoint.is_symlink():
        return
    info = endpoint.lstat()
    if info.st_uid != os.getuid():
        raise RuntimeError("The session socket must be owned by your Mac user")
    target = endpoint
    if stat.S_ISLNK(info.st_mode):
        target = Path(os.readlink(endpoint))
        digest = hashlib.sha256(os.fsencode(endpoint.parent.resolve() / endpoint.name)).hexdigest()
        parent = target.parent.lstat()
        if (not target.is_absolute() or target.name != digest
                or target.parent.name != "codex-daemon-" + str(os.getuid())
                or not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid()
                or stat.S_IMODE(parent.st_mode) != 0o700):
            raise RuntimeError("Refusing an unexpected Codex socket alias")
        if not target.exists():
            return  # A stale, verified alias may be replaced after restart.
        info = target.lstat()
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
        raise RuntimeError("Refusing to attach to an unexpected file at the session socket")


def ensure_server(home=None, executable=None):
    home = Path(home or os.environ.get("CODEX_HOME", str(Path.home() / ".codex")))
    directory = private_directory(home / "pocket-codex")
    endpoint = directory / "session.sock"
    if len(os.fsencode(endpoint)) > 100:
        raise RuntimeError("CODEX_HOME is too long for a private Unix socket; choose a shorter Mac path")
    lock_fd = os.open(directory / "startup.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock_fd, "a+") as lock:
        if os.fstat(lock.fileno()).st_uid != os.getuid():
            raise RuntimeError("The startup lock must be owned by your Mac user")
        fcntl.flock(lock, fcntl.LOCK_EX)
        validate_endpoint(endpoint)
        client = connect_socket(endpoint)
        if client is not None:
            endpoint.chmod(0o600)
            return client
        if endpoint.exists() or endpoint.is_symlink():
            endpoint.unlink()
        codex = executable or shutil.which("codex")
        if not codex:
            raise RuntimeError("Codex CLI is not on your Mac shell PATH")
        log_path = directory / "server.log"
        log_fd = os.open(log_path, os.O_CREAT | os.O_APPEND | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        with os.fdopen(log_fd, "ab", buffering=0) as log:
            if os.fstat(log.fileno()).st_uid != os.getuid():
                raise RuntimeError("The session log must be owned by your Mac user")
            process = subprocess.Popen([
                codex, "-c", 'approval_policy="never"', "-c", 'sandbox_mode="read-only"',
                "app-server", "--listen", "unix://" + str(endpoint)
            ], stdin=subprocess.DEVNULL, stdout=log, stderr=log,
               start_new_session=True, close_fds=True)
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            client = connect_socket(endpoint)
            if client is not None:
                endpoint.chmod(0o600)
                return client
            if process.poll() is not None:
                tail = log_path.read_bytes()[-2000:].decode("utf-8", "replace")
                raise RuntimeError("Persistent Codex could not start. Update Codex for Unix-socket support, or disable Keep Mac session running.\n" + tail)
            time.sleep(0.05)
        # Do not kill a server that may still be starting. A reconnect can reuse it.
        raise RuntimeError("Codex is taking too long to start; reconnect to retry")


class WebSocket:
    def __init__(self, connection):
        self.connection = connection
        self.buffer = bytearray()
        self.fragments = bytearray()
        self.fragmenting = False

    def upgrade(self):
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        self.connection.sendall((
            "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
            "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
            "Sec-WebSocket-Key: " + key + "\r\n\r\n").encode("ascii"))
        while b"\r\n\r\n" not in self.buffer:
            data = self.connection.recv(4096)
            if not data:
                raise RuntimeError("Codex closed the socket before the WebSocket handshake")
            self.buffer.extend(data)
            if len(self.buffer) > 16384:
                raise RuntimeError("Oversized WebSocket handshake")
        raw, remainder = bytes(self.buffer).split(b"\r\n\r\n", 1)
        self.buffer = bytearray(remainder)
        lines = raw.decode("iso-8859-1").split("\r\n")
        headers = dict(line.split(":", 1) for line in lines[1:] if ":" in line)
        headers = {key.lower(): value.strip() for key, value in headers.items()}
        expected = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()).decode("ascii")
        if (lines[0].split()[1:2] != ["101"] or headers.get("sec-websocket-accept") != expected
                or headers.get("upgrade", "").lower() != "websocket"
                or "upgrade" not in [token.strip() for token in headers.get("connection", "").lower().split(",")]):
            raise RuntimeError("Invalid WebSocket upgrade from the private Codex socket")

    def exact(self, count):
        while len(self.buffer) < count:
            chunk = self.connection.recv(min(65536, count - len(self.buffer)))
            if not chunk:
                raise EOFError("Codex socket closed")
            self.buffer.extend(chunk)
        result = bytes(self.buffer[:count])
        del self.buffer[:count]
        return result

    def send(self, data, opcode=1):
        if len(data) > MAX_MESSAGE:
            raise RuntimeError("Message exceeds the 16 MiB transport limit")
        length = len(data)
        prefix = bytes([0x80 | opcode])
        if length < 126:
            prefix += bytes([0x80 | length])
        elif length <= 65535:
            prefix += bytes([0x80 | 126]) + struct.pack("!H", length)
        else:
            prefix += bytes([0x80 | 127]) + struct.pack("!Q", length)
        mask = os.urandom(4)
        masked = bytes(value ^ mask[index % 4] for index, value in enumerate(data))
        self.connection.sendall(prefix + mask + masked)

    def receive(self):
        first, second = self.exact(2)
        final, opcode = bool(first & 0x80), first & 0x0F
        if first & 0x70 or second & 0x80:
            raise RuntimeError("Unexpected WebSocket extension or masked server frame")
        length = second & 0x7F
        if length == 126:
            length = struct.unpack("!H", self.exact(2))[0]
        elif length == 127:
            length = struct.unpack("!Q", self.exact(8))[0]
        if length > MAX_MESSAGE or (opcode >= 8 and (not final or length > 125)):
            raise RuntimeError("Invalid or oversized WebSocket frame")
        data = self.exact(length)
        if opcode == 8:
            raise EOFError("Codex closed the WebSocket")
        if opcode == 9:
            self.send(data, opcode=10)
            return None
        if opcode == 10:
            return None
        if opcode == 1:
            if self.fragmenting:
                raise RuntimeError("Unexpected new message during fragmented response")
            if final:
                return data
            self.fragmenting = True
            self.fragments = bytearray(data)
        elif opcode == 0:
            if not self.fragmenting:
                raise RuntimeError("Unexpected continuation frame")
            self.fragments.extend(data)
        else:
            raise RuntimeError("Codex sent a non-text WebSocket message")
        if len(self.fragments) > MAX_MESSAGE:
            raise RuntimeError("Fragmented message exceeds transport limit")
        if final:
            result = bytes(self.fragments)
            self.fragments.clear()
            self.fragmenting = False
            return result
        return None


def relay(connection, stdin=None, stdout=None):
    stdin = stdin or sys.stdin.buffer
    stdout = stdout or sys.stdout.buffer
    websocket = WebSocket(connection)
    websocket.upgrade()
    selector = selectors.DefaultSelector()
    selector.register(stdin, selectors.EVENT_READ, "input")
    selector.register(connection, selectors.EVENT_READ, "server")
    incoming = bytearray()
    last_ping = time.monotonic()
    try:
        while True:
            events = [(None, None)] if websocket.buffer else selector.select(timeout=20)
            if time.monotonic() - last_ping >= 20:
                websocket.send(b"pocket-codex", opcode=9)
                last_ping = time.monotonic()
            for key, _ in events:
                if key is None or key.data == "server":
                    message = websocket.receive()
                    if message is not None:
                        value = json.loads(message)
                        stdout.write(json.dumps(value, separators=(",", ":")).encode("utf-8") + b"\n")
                        stdout.flush()
                else:
                    chunk = os.read(stdin.fileno(), 65536)
                    if not chunk:
                        return
                    incoming.extend(chunk)
                    if len(incoming) > MAX_MESSAGE and b"\n" not in incoming:
                        raise RuntimeError("Input message exceeds transport limit")
                    while b"\n" in incoming:
                        line, remainder = incoming.split(b"\n", 1)
                        incoming = bytearray(remainder)
                        if line.strip():
                            json.loads(line)  # Fail before forwarding malformed protocol data.
                            websocket.send(bytes(line))
    finally:
        selector.close()
        # Only close this client's transport. Never stop the detached app-server.
        try:
            websocket.send(b"", opcode=8)
        except OSError:
            pass
        connection.close()


def main():
    os.umask(0o077)
    try:
        relay(ensure_server())
    except (EOFError, BrokenPipeError):
        return 0
    except Exception as error:
        print("Pocket Codex persistent session: " + str(error), file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
