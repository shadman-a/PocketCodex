import base64
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import textwrap
import unittest

BRIDGE_PATH = Path(__file__).resolve().parents[1] / "PocketCodex/MacBridge/pocket_codex_bridge.py"
spec = importlib.util.spec_from_file_location("pocket_bridge", BRIDGE_PATH)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


class MemorySocket:
    def __init__(self, data=b""):
        self.incoming = bytearray(data)
        self.outgoing = bytearray()
    def recv(self, count):
        chunk = bytes(self.incoming[:count])
        del self.incoming[:count]
        return chunk
    def sendall(self, data):
        self.outgoing.extend(data)


def server_frame(data, opcode=1, final=True):
    flag = (0x80 if final else 0) | opcode
    length = len(data)
    if length < 126:
        return bytes([flag, length]) + data
    if length <= 65535:
        return bytes([flag, 126]) + struct.pack("!H", length) + data
    return bytes([flag, 127]) + struct.pack("!Q", length) + data


def decode_client_frame(data):
    first, second = data[:2]
    assert second & 0x80
    length = second & 0x7F
    offset = 2
    if length == 126:
        length = struct.unpack("!H", data[offset:offset + 2])[0]
        offset += 2
    elif length == 127:
        length = struct.unpack("!Q", data[offset:offset + 8])[0]
        offset += 8
    mask = data[offset:offset + 4]
    payload = data[offset + 4:offset + 4 + length]
    return first & 0xF, bytes(value ^ mask[index % 4] for index, value in enumerate(payload))


class WebSocketTests(unittest.TestCase):
    def test_client_frames_are_masked_at_each_length_boundary(self):
        for length in [0, 125, 126, 65535, 65536]:
            connection = MemorySocket()
            client = bridge.WebSocket(connection)
            payload = bytes(index % 251 for index in range(length))
            client.send(payload)
            self.assertEqual(decode_client_frame(bytes(connection.outgoing)), (1, payload))

    def test_fragmented_json_and_interleaved_ping(self):
        data = (server_frame(b'{"result":', final=False)
                + server_frame(b"keepalive", opcode=9)
                + server_frame(b'42}', opcode=0))
        connection = MemorySocket(data)
        client = bridge.WebSocket(connection)
        self.assertIsNone(client.receive())
        self.assertIsNone(client.receive())
        self.assertEqual(decode_client_frame(bytes(connection.outgoing)), (10, b"keepalive"))
        self.assertEqual(json.loads(client.receive()), {"result": 42})

    def test_oversized_and_unexpected_frames_fail_before_payload_allocation(self):
        oversized = bytes([0x81, 127]) + struct.pack("!Q", bridge.MAX_MESSAGE + 1)
        for data in [oversized, server_frame(b"orphan", opcode=0), bytes([0x81, 0x80]), server_frame(b"bad", opcode=9, final=False)]:
            with self.assertRaises(RuntimeError):
                bridge.WebSocket(MemorySocket(data)).receive()

    def test_bad_upgrade_is_rejected(self):
        client = bridge.WebSocket(MemorySocket(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: wrong\r\n\r\n"))
        with self.assertRaisesRegex(RuntimeError, "Invalid WebSocket"):
            client.upgrade()


FAKE_CODEX = r'''
import base64, hashlib, json, os, socket, struct, sys, threading
from pathlib import Path
endpoint = sys.argv[sys.argv.index("--listen") + 1].removeprefix("unix://")
Path(os.environ["POCKET_CODEX_TEST_PID"]).write_text(str(os.getpid()))
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(endpoint)
server.listen(8)
state = {"count": 0}
lock = threading.Lock()
def exact(connection, length):
    data = b""
    while len(data) < length:
        chunk = connection.recv(length - len(data))
        if not chunk: raise EOFError()
        data += chunk
    return data
def handle(connection):
    try:
        raw = b""
        while b"\r\n\r\n" not in raw:
            raw += connection.recv(4096)
        key = next(line.split(b":", 1)[1].strip() for line in raw.split(b"\r\n") if line.lower().startswith(b"sec-websocket-key:"))
        accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        connection.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: keep-alive,Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        while True:
            first, second = exact(connection, 2)
            opcode = first & 15
            length = second & 127
            if length == 126: length = struct.unpack("!H", exact(connection, 2))[0]
            if length == 127: length = struct.unpack("!Q", exact(connection, 8))[0]
            mask = exact(connection, 4)
            data = exact(connection, length)
            data = bytes(value ^ mask[index % 4] for index, value in enumerate(data))
            if opcode == 8: return
            if opcode in (9, 10): continue
            request = json.loads(data)
            with lock:
                state["count"] += 1
                payload = json.dumps({"id": request["id"], "result": {"count": state["count"], "pid": os.getpid()}}).encode()
            prefix = bytes([0x81, len(payload)]) if len(payload) < 126 else bytes([0x81, 126]) + struct.pack("!H", len(payload))
            connection.sendall(prefix + payload)
    except (EOFError, OSError): pass
    finally: connection.close()
while True:
    client, _ = server.accept()
    threading.Thread(target=handle, args=(client,), daemon=True).start()
'''


class PersistentSessionTests(unittest.TestCase):
    def test_two_phone_transports_reuse_the_same_detached_mac_process(self):
        with tempfile.TemporaryDirectory(prefix="pcx-", dir="/tmp") as temporary:
            root = Path(temporary)
            executable = root / "codex"
            executable.write_text("#!" + sys.executable + "\n" + textwrap.dedent(FAKE_CODEX))
            executable.chmod(0o700)
            pid_file = root / "pid"
            environment = dict(os.environ, POCKET_CODEX_TEST_PID=str(pid_file))
            pid = None
            try:
                responses = []
                for request_id in [1, 2]:
                    wrapper = "import importlib.util, sys\nspec = importlib.util.spec_from_file_location('bridge', sys.argv[1])\nmodule = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(module)\nmodule.relay(module.ensure_server(sys.argv[2], executable=sys.argv[3]))"
                    process = subprocess.Popen([sys.executable, "-u", "-c", wrapper, str(BRIDGE_PATH), str(root / "home"), str(executable)], env=environment,
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                    try:
                        process.stdin.write(json.dumps({"id": request_id, "method": "test/read", "params": {}}).encode() + b"\n")
                        process.stdin.flush()
                        response = json.loads(process.stdout.readline())
                        responses.append(response["result"])
                        pid = response["result"]["pid"]
                        process.stdin.close()
                        self.assertEqual(process.wait(timeout=10), 0, process.stderr.read().decode())
                        os.kill(pid, 0)  # Closing the phone's stdin did not stop the Mac process.
                    finally:
                        if process.poll() is None: process.kill(); process.wait()
                        process.stdout.close(); process.stderr.close()
                self.assertEqual([value["count"] for value in responses], [1, 2])
                self.assertEqual(responses[0]["pid"], responses[1]["pid"])
                self.assertEqual(stat.S_IMODE((root / "home/pocket-codex").stat().st_mode), 0o700)
                self.assertEqual(stat.S_IMODE((root / "home/pocket-codex/session.sock").stat().st_mode), 0o600)
            finally:
                if pid is None and pid_file.exists(): pid = int(pid_file.read_text())
                if pid:
                    try: os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError: pass

    def test_codex_hashed_socket_alias_is_validated(self):
        with tempfile.TemporaryDirectory(prefix="p", dir="/tmp") as folder:
            root = Path(folder)
            endpoint = root / "session.sock"
            private = root / ("codex-daemon-" + str(os.getuid()))
            private.mkdir(mode=0o700)
            digest = hashlib.sha256(os.fsencode(endpoint.parent.resolve() / endpoint.name)).hexdigest()
            target = private / digest
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                listener.bind(str(target))
                endpoint.symlink_to(target)
                bridge.validate_endpoint(endpoint)
                private.chmod(0o755)
                with self.assertRaises(RuntimeError):
                    bridge.validate_endpoint(endpoint)
                private.chmod(0o700)
                endpoint.unlink()
                endpoint.symlink_to(private / "unexpected")
                with self.assertRaises(RuntimeError):
                    bridge.validate_endpoint(endpoint)
            finally:
                listener.close()

    def test_symlink_session_directory_is_rejected(self):
        with tempfile.TemporaryDirectory(prefix="pcx-", dir="/tmp") as temporary:
            root = Path(temporary)
            (root / "target").mkdir()
            (root / "pocket-codex").symlink_to(root / "target")
            with self.assertRaisesRegex(RuntimeError, "must be a directory"):
                bridge.ensure_server(root)


if __name__ == "__main__":
    unittest.main()
