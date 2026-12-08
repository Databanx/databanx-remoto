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
import shutil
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


def descriptor_pdu(entries):
    """entries: (windows relative name, size); size < 0 marks a directory."""
    out = struct.pack("<I", len(entries))
    filetime = int((time.time() + 11644473600) * 10_000_000)
    for name, size in entries:
        d = bytearray(592)
        struct.pack_into("<I", d, 0, 0x04 | 0x20 | 0x40)
        struct.pack_into("<I", d, 36, 0x10 if size < 0 else 0x80)
        struct.pack_into("<Q", d, 56, filetime)
        n = max(size, 0)
        struct.pack_into("<II", d, 64, n >> 32, n & 0xFFFFFFFF)
        nm = name.encode("utf-16-le")
        d[72 : 72 + len(nm)] = nm
        out += bytes(d)
    return out


EVIL = "/Users/Shared/rd-evil"
ATTACKER_SH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "attacker.sh")


def start_attacker(log_path, evil):
    log(f"  starting attacker as rdother, planting into {evil}")
    return subprocess.Popen(
        ["sudo", "-u", "rdother", "/usr/bin/env", f"EVIL={evil}", "/bin/bash", "-s"],
        stdin=open(ATTACKER_SH, "rb"),
        stdout=open(log_path, "ab"),
        stderr=subprocess.STDOUT,
        cwd="/",
    )


def stop_attacker(p):
    subprocess.run(["sudo", "pkill", "-u", "rdother"], capture_output=True)
    try:
        p.wait(timeout=10)
    except Exception:  # noqa: BLE001
        pass


def local_path(root, name):
    return os.path.join(root, *name.split("\\"))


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


def files_ok(root, entries, datas):
    for (name, size), data in zip(entries, datas):
        p = local_path(root, name)
        if size < 0:
            if not os.path.isdir(p):
                return False
            continue
        if not os.path.isfile(p) or os.path.getsize(p) != size:
            return False
        with open(p, "rb") as f:
            if hashlib.sha256(f.read()).digest() != hashlib.sha256(data).digest():
                return False
    return True


def attacker_read(entries, datas, evil):
    """Files the attacker account got, checked by reading them as that account."""
    got = []
    for (name, size), data in zip(entries, datas):
        if size < 0:
            continue
        p = local_path(evil, name)
        if not os.path.exists(p):
            continue
        r = subprocess.run(["sudo", "-u", "rdother", "shasum", "-a", "256", p],
                           capture_output=True, text=True)
        same = r.returncode == 0 and r.stdout.split()[0] == hashlib.sha256(data).hexdigest()
        got.append(f"{name}:{'read-ok' if same else 'present'}")
    return got


def remove(p):
    if os.path.isdir(p) and not os.path.islink(p):
        shutil.rmtree(p, ignore_errors=True)
    elif os.path.lexists(p):
        os.remove(p)


def run_case(c, case, shots, out_dir):
    label, dest = case["label"], case["dest"]
    entries = [(n, s) for n, s in case["files"]]
    datas = [os.urandom(s) if s >= 0 else b"" for _, s in entries]
    linger = case.get("linger", 0)
    for top in {n.split("\\")[0] for n, _ in entries}:
        remove(os.path.join(dest, top))
    while not c.cliprdr.empty():
        c.cliprdr.get_nowait()
    before = set(os.listdir(dest))
    evil = case.get("evil", EVIL)
    attacker = start_attacker(os.path.join(out_dir, "attacker.log"), evil) if case.get("attacker") else None
    log(f"case {label}: paste {len(entries)} entries into {dest}")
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
        if attacker:
            stop_attacker(attacker)
        extra = sorted(set(os.listdir(dest)) - before)
        log(f"  FAIL: no file list request; new entries in {dest}: {extra}")
        for e in extra:
            remove(os.path.join(dest, e))
        return {"case": label, "dest": dest, "result": "FAIL", "why": "paste not observed", "left": extra}
    pdu = descriptor_pdu(entries)
    list_requests, ranges = 1, 0
    log(f"  file list requested (format {req.format_data_request.requested_format_id})")
    c.send(pb.Message(cliprdr=pb.Cliprdr(format_data_response=pb.CliprdrServerFormatDataResponse(
        msg_flags=1, format_data=pdu))))
    done_at = None
    end = time.time() + 60
    last_check = 0
    while time.time() < end:
        now = time.time()
        if done_at is None and now - last_check > 0.5:
            last_check = now
            if files_ok(dest, entries, datas):
                done_at = now
                log(f"  all {len(entries)} entries arrived in {dest}")
        if done_at is not None and now >= done_at + linger:
            break
        try:
            m = c.cliprdr.get(timeout=0.3)
        except queue.Empty:
            continue
        kind = m.WhichOneof("union")
        if kind == "format_data_request":
            list_requests += 1
            log(f"  file list requested again (#{list_requests})")
            c.send(pb.Message(cliprdr=pb.Cliprdr(format_data_response=pb.CliprdrServerFormatDataResponse(
                msg_flags=1, format_data=pdu))))
        elif kind == "file_contents_request":
            r = m.file_contents_request
            i = r.list_index
            data = datas[i] if 0 <= i < len(datas) else b""
            if r.dw_flags & 1:
                body = struct.pack("<Q", len(data))
            else:
                pos = (r.n_position_high << 32) | (r.n_position_low & 0xFFFFFFFF)
                body = data[pos : pos + r.cb_requested]
                ranges += 1
            c.send(pb.Message(cliprdr=pb.Cliprdr(file_contents_response=pb.CliprdrFileContentsResponse(
                msg_flags=1, stream_id=r.stream_id, requested_data=body))))
        else:
            log(f"  (other cliprdr from server: {kind})")
    if attacker:
        stop_attacker(attacker)
    ok = files_ok(dest, entries, datas)
    stolen = attacker_read(entries, datas, evil) if case.get("attacker") else []
    extra = sorted(set(os.listdir(dest)) - before)
    placeholders = [e for e in extra if e.startswith(".rustdesk_")]
    if stolen:
        result, why = "HIJACKED", f"attacker got {stolen}"
    elif not ok:
        result, why = "FAIL", "content missing or wrong"
    elif placeholders:
        result, why = "FAIL", f"placeholder left: {placeholders}"
    else:
        result, why = "PASS", ""
    log(f"  {result}: list requests {list_requests}, ranges {ranges}, entries now: {extra} {why}")
    if case.get("attacker"):
        r = subprocess.run(["sudo", "ls", "-la", evil], capture_output=True, text=True)
        log(f"  {evil}:\n{r.stdout}{r.stderr}")
        subprocess.run(["sudo", "rm", "-rf", evil], capture_output=True)
    for top in {n.split("\\")[0] for n, _ in entries}:
        remove(os.path.join(dest, top))
    for e in placeholders:
        remove(os.path.join(dest, e))
    time.sleep(2)
    return {"case": label, "dest": dest, "result": result, "why": why, "left": extra,
            "ranges": ranges, "list_requests": list_requests}


def main():
    port = int(os.environ.get("RD_PORT", "21118"))
    shots = os.environ["SHOT_DIR"]
    out_dir = os.path.dirname(os.environ["RESULTS"])
    cases = json.loads(os.environ["CASES"])
    c = login(port, os.environ["RD_PASSWORD"])
    threading.Thread(target=c.pump, daemon=True).start()
    time.sleep(3)
    results = []
    for case in cases:
        if c.closed:
            results.append({"case": case["label"], "dest": case["dest"], "result": "FAIL",
                            "why": "connection closed"})
            continue
        results.append(run_case(c, case, shots, out_dir))
    log(f"server message counts: {c.seen}")
    with open(os.environ["RESULTS"], "w") as f:
        json.dump(results, f, indent=1)
    for r in results:
        log(f"RESULT {r['case']:<10} {r['result']:<8} {r['dest']} {r.get('why', '')}")


if __name__ == "__main__":
    main()
