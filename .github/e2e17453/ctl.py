#!/usr/bin/env python3
"""Stand-in controlling peer for the #17453 e2e run.

Logs in to a real `rustdesk --server` over direct IP access, announces a copied file the way a
Windows controller does (FileGroupDescriptorW + FileContents), has Finder paste it into each
destination, then serves the format data and file contents the Mac asks for, and checks the
pasted file.
"""
import hashlib
import json
import os
import queue
import random
import socket
import struct
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.environ["GEN_DIR"])
import message_pb2 as pb  # noqa: E402

FD_ID, FC_ID = 49334, 49267
FD_NAME, FC_NAME = "FileGroupDescriptorW", "FileContents"


def frame(b):
    n = len(b)
    if n <= 0x3F:
        return struct.pack("<B", n << 2) + b
    if n <= 0x3FFF:
        return struct.pack("<H", (n << 2) | 1) + b
    if n <= 0x3FFFFF:
        h = (n << 2) | 2
        return struct.pack("<HB", h & 0xFFFF, h >> 16) + b
    return struct.pack("<I", (n << 2) | 3) + b


class Conn:
    def __init__(self, port):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=30)
        self.buf = b""
        self.lock = threading.Lock()
        self.cliprdr = queue.Queue()
        self.seen = {}
        self.closed = False

    def send(self, msg):
        with self.lock:
            self.s.sendall(frame(msg.SerializeToString()))

    def read(self):
        while True:
            if self.buf:
                hl = (self.buf[0] & 3) + 1
                if len(self.buf) >= hl:
                    n = int.from_bytes(self.buf[:hl], "little") >> 2
                    if len(self.buf) >= hl + n:
                        m = pb.Message()
                        m.ParseFromString(self.buf[hl : hl + n])
                        self.buf = self.buf[hl + n :]
                        return m
            d = self.s.recv(1 << 16)
            if not d:
                raise EOFError("server closed the connection")
            self.buf += d

    def pump(self):
        self.s.settimeout(None)
        try:
            while True:
                m = self.read()
                kind = m.WhichOneof("union")
                if kind not in self.seen:
                    self.seen[kind] = 0
                    log(f"first message from server: {kind}")
                self.seen[kind] += 1
                if kind == "test_delay" and not m.test_delay.from_client:
                    self.send(m)
                elif kind == "cliprdr":
                    self.cliprdr.put(m.cliprdr)
                elif kind == "message_box":
                    log(f"server message box: {m.message_box}")
                elif kind == "misc" and m.misc.WhichOneof("union") in ("close_reason",):
                    log(f"server misc: {m.misc}")
        except Exception as e:  # noqa: BLE001
            self.closed = True
            log(f"reader stopped: {e!r}")


T0 = time.time()


def log(s):
    print(f"[{time.time() - T0:7.2f}] {s}", flush=True)


def login(port, password):
    c = Conn(port)
    while True:
        m = c.read()
        if m.WhichOneof("union") == "hash":
            break
    salt, challenge = m.hash.salt, m.hash.challenge
    h1 = hashlib.sha256(password.encode() + salt.encode()).digest()
    lr = pb.LoginRequest(
        username="127.0.0.1",
        password=hashlib.sha256(h1 + challenge.encode()).digest(),
        my_id="987654321",
        my_name="e2e-controller",
        version="1.5.4",
        my_platform="Windows",
        session_id=random.getrandbits(62),
    )
    lr.option.enable_file_transfer = pb.OptionMessage.BoolOption.Value("Yes")
    c.send(pb.Message(login_request=lr))
    while True:
        m = c.read()
        kind = m.WhichOneof("union")
        if kind == "login_response":
            r = m.login_response
            if r.WhichOneof("union") == "error":
                raise SystemExit(f"login failed: {r.error}")
            pi = r.peer_info
            log(f"logged in: {pi.platform} {pi.version} {pi.hostname}")
            return c
        if kind == "test_delay":
            c.send(m)


def descriptor_pdu(name, size):
    d = bytearray(592)
    struct.pack_into("<I", d, 0, 0x04 | 0x20 | 0x40)
    struct.pack_into("<I", d, 36, 0x80)
    filetime = int((time.time() + 11644473600) * 10_000_000)
    struct.pack_into("<Q", d, 56, filetime)
    struct.pack_into("<II", d, 64, size >> 32, size & 0xFFFFFFFF)
    nm = name.encode("utf-16-le")
    d[72 : 72 + len(nm)] = nm
    return struct.pack("<I", 1) + bytes(d)


FINDER_PASTE = """
on run argv
  set dest to item 1 of argv
  tell application "Finder"
    activate
    close every window
    open (POSIX file dest as alias)
  end tell
  delay 2
  tell application "System Events"
    tell process "Finder" to set frontmost to true
    delay 0.5
    keystroke "v" using command down
  end tell
end run
"""


def finder_paste(dest, shot):
    r = subprocess.run(
        ["osascript", "-e", FINDER_PASTE, dest], capture_output=True, text=True, timeout=60
    )
    if r.returncode != 0:
        log(f"osascript failed: {r.stderr.strip()}")
    subprocess.run(["screencapture", "-x", shot], capture_output=True, timeout=30)


def wait_cliprdr(c, kind, timeout):
    end = time.time() + timeout
    while time.time() < end:
        try:
            m = c.cliprdr.get(timeout=0.5)
        except queue.Empty:
            continue
        got = m.WhichOneof("union")
        if got == kind:
            return m
        log(f"  (other cliprdr from server: {got})")
    return None


def run_case(c, label, dest, size, shots):
    name = f"rd-e2e-{label}.bin"
    data = os.urandom(size)
    target = os.path.join(dest, name)
    if os.path.exists(target):
        os.remove(target)
    while not c.cliprdr.empty():
        c.cliprdr.get_nowait()
    before = set(os.listdir(dest))
    log(f"case {label}: paste into {dest}")
    c.send(
        pb.Message(
            cliprdr=pb.Cliprdr(
                format_list=pb.CliprdrServerFormatList(
                    formats=[
                        pb.CliprdrFormat(id=FD_ID, format=FD_NAME),
                        pb.CliprdrFormat(id=FC_ID, format=FC_NAME),
                    ]
                )
            )
        )
    )
    time.sleep(1.5)
    finder_paste(dest, os.path.join(shots, f"{label}.png"))
    req = wait_cliprdr(c, "format_data_request", 20)
    if req is None:
        extra = sorted(set(os.listdir(dest)) - before)
        log(f"  FAIL: no file list request; new entries in {dest}: {extra}")
        for e in extra:
            p = os.path.join(dest, e)
            if os.path.isfile(p):
                os.remove(p)
        return {"case": label, "dest": dest, "result": "FAIL", "why": "paste not observed", "left": extra}
    log(f"  file list requested (format {req.format_data_request.requested_format_id})")
    c.send(
        pb.Message(
            cliprdr=pb.Cliprdr(
                format_data_response=pb.CliprdrServerFormatDataResponse(
                    msg_flags=1, format_data=descriptor_pdu(name, size)
                )
            )
        )
    )
    sent, ranges = 0, 0
    end = time.time() + 60
    while sent < size and time.time() < end:
        m = wait_cliprdr(c, "file_contents_request", end - time.time())
        if m is None:
            break
        r = m.file_contents_request
        pos = (r.n_position_high << 32) | (r.n_position_low & 0xFFFFFFFF)
        chunk = data[pos : pos + r.cb_requested]
        c.send(
            pb.Message(
                cliprdr=pb.Cliprdr(
                    file_contents_response=pb.CliprdrFileContentsResponse(
                        msg_flags=1, stream_id=r.stream_id, requested_data=chunk
                    )
                )
            )
        )
        sent = max(sent, pos + len(chunk))
        ranges += 1
    log(f"  served {sent} of {size} bytes in {ranges} range requests")
    want = hashlib.sha256(data).hexdigest()
    end = time.time() + 20
    ok = False
    while time.time() < end:
        if os.path.isfile(target) and os.path.getsize(target) == size:
            with open(target, "rb") as f:
                ok = hashlib.sha256(f.read()).hexdigest() == want
            if ok:
                break
        time.sleep(0.5)
    extra = sorted(set(os.listdir(dest)) - before)
    log(f"  {'PASS' if ok else 'FAIL'}: entries now: {extra}")
    if os.path.exists(target):
        os.remove(target)
    time.sleep(2)
    return {"case": label, "dest": dest, "result": "PASS" if ok else "FAIL",
            "why": "" if ok else "content missing or wrong", "left": extra, "ranges": ranges}


def main():
    port = int(os.environ.get("RD_PORT", "21118"))
    shots = os.environ["SHOT_DIR"]
    cases = json.loads(os.environ["CASES"])
    c = login(port, os.environ["RD_PASSWORD"])
    threading.Thread(target=c.pump, daemon=True).start()
    time.sleep(3)
    results = []
    for label, dest, size in cases:
        if c.closed:
            results.append({"case": label, "dest": dest, "result": "FAIL", "why": "connection closed"})
            continue
        results.append(run_case(c, label, dest, size, shots))
    log(f"server message counts: {c.seen}")
    with open(os.environ["RESULTS"], "w") as f:
        json.dump(results, f, indent=1)
    for r in results:
        log(f"RESULT {r['case']:<12} {r['result']:<5} {r['dest']} {r.get('why', '')}")


if __name__ == "__main__":
    main()
