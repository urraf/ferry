#!/usr/bin/env python3
"""Ferry reference peer: protocol v1 + v1.1 (resume, parallel streams). See ../PROTOCOL.md.
Python 3 stdlib only.

  python3 -I tools/ferry.py discover [--seconds N]
  python3 -I tools/ferry.py receive [--dir D] [--port 47000] [--auto-accept] [--name N] [--streams N] [--v1]
  python3 -I tools/ferry.py send (--to IP[:PORT] | --name SUBSTR) [--as NAME] [--sender-id UUID]
                                 [--streams N] [--fail-after BYTES [--retry]] [--v1]  FILE_OR_DIR... | --text "..."
  python3 -I tools/ferry.py selftest
"""
import argparse, collections, errno, hashlib, json, mimetypes, os, re, secrets, select, shutil, signal
import socket, struct, subprocess, sys, tempfile, threading, time, uuid

MAGIC, VERSION = b"FERY", 1
TCP_PORT, UDP_PORT = 47000, 47001
MAX_FRAME = 1 << 20
BUF = 1 << 20                 # 1 MiB I/O buffer
SOCKBUF = 4 << 20             # 4 MiB SO_SNDBUF / SO_RCVBUF
SEND_CHUNK = 16 << 20         # sendfile() slice between progress updates
PEER_TTL = 8.0

# v1.1
CAPS = ["resume", "multistream"]
CHUNK_SIZE = 4 << 20                      # chunkSize we offer
MIN_CHUNK, MAX_CHUNK = 64 << 10, 64 << 20  # chunkSize range we accept from a sender
DEFAULT_STREAMS, MAX_STREAMS = 4, 8
PARTIAL_DIR = ".ferry-partial"
PARTIAL_TTL = 7 * 24 * 3600               # resume state expires after 7 days
IDLE_TIMEOUT = 120                        # receiver drops a v1.1 session with no data for this long
RETRY_EVERY, RETRY_FOR = 3.0, 120.0       # sender auto-reconnect
TID_RE = re.compile(r"[0-9a-f]{32}")


def log(*a):
    print(*a, file=sys.stderr, flush=True)


# ---------------------------------------------------------------- errors
class PeerClosed(ConnectionError):
    """The other side closed the TCP connection in the middle of something."""


class ProtocolError(ValueError):
    """The other side sent something the protocol does not allow."""


class SimulatedDrop(ConnectionError):
    """--fail-after cut the connections on purpose."""


def explain(e, where):
    """Turn a socket/protocol exception into one human-readable sentence. `where` names the peer."""
    if isinstance(e, SimulatedDrop):
        return str(e)
    if isinstance(e, PeerClosed):
        return f"{where}: {e} (it quit, cancelled, or the network dropped)"
    if isinstance(e, ConnectionRefusedError):
        return f"connection refused by {where} (is the receiver running and listening on that port?)"
    if isinstance(e, ConnectionResetError):
        return f"connection reset by {where} (it quit or the network dropped)"
    if isinstance(e, BrokenPipeError):
        return f"connection to {where} broke while sending (it closed the connection or the network dropped)"
    if isinstance(e, TimeoutError):
        return f"timed out talking to {where} (network unreachable or the peer stalled)"
    if isinstance(e, OSError) and e.errno in (errno.EHOSTUNREACH, errno.ENETUNREACH, errno.EHOSTDOWN,
                                              errno.ENETDOWN, errno.EADDRNOTAVAIL):
        return f"{where} is unreachable ({e.strerror}); are both devices on the same network?"
    if isinstance(e, ValueError):
        return f"protocol error from {where}: {e}"
    if isinstance(e, OSError):
        return f"network error with {where}: {e}"
    return f"{type(e).__name__}: {e}"


# ---------------------------------------------------------------- socket helpers
def tune(s):
    for level, opt, val in ((socket.SOL_SOCKET, socket.SO_SNDBUF, SOCKBUF), (socket.SOL_SOCKET, socket.SO_RCVBUF, SOCKBUF),
                            (socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)):
        try:
            s.setsockopt(level, opt, val)
        except OSError:
            pass


def shut(s):
    """Kill a socket from another thread (unblocks any recv/send on it)."""
    try:
        s.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


def recv_exact(s, n, what="receiving data"):
    data = bytearray()
    while len(data) < n:
        chunk = s.recv(n - len(data))
        if not chunk:
            raise PeerClosed(f"connection closed by the other side while {what}")
        data += chunk
    return bytes(data)


def recv_into_exact(s, mv, n, what="receiving data"):
    got = 0
    while got < n:
        k = s.recv_into(mv[got:n])
        if k == 0:
            raise PeerClosed(f"connection closed by the other side while {what}")
        got += k


def pwrite_all(fd, mv, offset):
    while len(mv):
        n = os.pwrite(fd, mv, offset)
        mv, offset = mv[n:], offset + n


def send_frame(s, obj):
    data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    s.sendall(struct.pack(">I", len(data)) + data)


def read_frame(s, what="reading a message"):
    (n,) = struct.unpack(">I", recv_exact(s, 4, what))
    if n > MAX_FRAME:
        raise ProtocolError(f"frame too large ({n} bytes)")
    obj = json.loads(recv_exact(s, n, what).decode("utf-8"))
    if not isinstance(obj, dict):
        raise ProtocolError("frame is not a JSON object")
    return obj


def is_int(v):
    return type(v) is int     # bool is not a valid size/index


class Progress:
    """Throttled (<=10/s) single-line progress with MB/s. Thread-safe."""
    def __init__(self, total, label, quiet=False):
        self.total, self.label, self.quiet = total, label, quiet
        self.done, self.t0, self.last = 0, time.monotonic(), 0.0
        self.lock = threading.Lock()

    def add(self, n):
        with self.lock:
            self.done += n
            now = time.monotonic()
            if not self.quiet and (now - self.last >= 0.1 or self.done >= self.total):
                self.last = now
                pct = 100.0 * self.done / self.total if self.total else 100.0
                sys.stderr.write(f"\r{self.label} {pct:5.1f}%  {self.done / 1e6:9.1f} / "
                                 f"{self.total / 1e6:.1f} MB  {self.rate():7.1f} MB/s ")
                sys.stderr.flush()

    def elapsed(self): return max(time.monotonic() - self.t0, 1e-9)
    def rate(self): return self.done / 1e6 / self.elapsed()
    def finish(self): self.quiet or not self.total or sys.stderr.write("\n")


# ---------------------------------------------------------------- chunks (v1.1)
def n_chunks(size, cs):
    return -(-size // cs)


def chunk_len(size, cs, c):
    return min(cs, size - c * cs)


def bits_to_ranges(bits):
    """bytearray of 0/1 per chunk -> [[start, end), ...]"""
    ranges, start = [], None
    for c, b in enumerate(bits):
        if b and start is None:
            start = c
        elif not b and start is not None:
            ranges.append([start, c])
            start = None
    if start is not None:
        ranges.append([start, len(bits)])
    return ranges


def ranges_to_bits(ranges, n):
    """Inverse of bits_to_ranges; silently ignores malformed or out-of-range entries."""
    bits = bytearray(n)
    for r in ranges if isinstance(ranges, list) else []:
        if isinstance(r, list) and len(r) == 2 and all(map(is_int, r)):
            s, e = max(0, r[0]), min(n, r[1])
            if s < e:
                bits[s:e] = b"\x01" * (e - s)
    return bits


def chunk_bytes(sizes, bits_per_file, cs, present=True):
    """Total bytes of the chunks that are (present=True) or are not (False) marked in the bitmaps."""
    total = 0
    for size, bits in zip(sizes, bits_per_file):
        for c, b in enumerate(bits):
            if bool(b) == present:
                total += chunk_len(size, cs, c)
    return total


def transfer_id(sender_id, files):
    """files: [(name, size, mtime_ms), ...] in offer order -> 32 hex chars (PROTOCOL.md v1.1)."""
    text = sender_id + "\n" + "".join(f"{name}\t{size}\t{mtime}\n" for name, size, mtime in files)
    return hashlib.sha256(text.encode("utf-8")).hexdigest()[:32]


# ---------------------------------------------------------------- discovery
def broadcast_addrs():
    out = set()
    for cmd in (["ifconfig"], ["ip", "-4", "-o", "addr"]):
        if shutil.which(cmd[0]):
            try:
                txt = subprocess.run(cmd, capture_output=True, text=True, timeout=3).stdout
            except (OSError, subprocess.SubprocessError):
                continue
            for ip, bcast in re.findall(r"inet (\d+\.\d+\.\d+\.\d+)\S*.*?(?:broadcast|brd) (\d+\.\d+\.\d+\.\d+)", txt):
                if not ip.startswith("127."):
                    out.add(bcast)
            break
    return out


class Beacon:
    """UDP beacon: announce every 2 s, record peers, reply unicast to announces."""
    def __init__(self, ident, name, port, verbose=False):
        self.me = {"app": "ferry", "v": 1, "type": "announce", "id": ident,
                   "name": name, "platform": "cli", "port": port}
        self.peers, self.verbose, self.stop = {}, verbose, threading.Event()
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if hasattr(socket, "SO_REUSEPORT"):
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        try:
            self.sock.bind(("0.0.0.0", UDP_PORT))
        except OSError as e:
            log(f"warning: cannot bind UDP {UDP_PORT} ({e}); only announcing")
        self.sock.settimeout(0.5)

    def start(self):
        for fn in (self._announce_loop, self._listen_loop):
            threading.Thread(target=fn, daemon=True).start()
        return self

    def _announce_loop(self):
        msg = json.dumps(self.me).encode()
        targets = {"255.255.255.255"} | broadcast_addrs()
        while not self.stop.is_set():
            for t in targets:
                try:
                    self.sock.sendto(msg, (t, UDP_PORT))
                except OSError:
                    pass
            self.stop.wait(2.0)

    def _listen_loop(self):
        while not self.stop.is_set():
            try:
                data, (ip, _) = self.sock.recvfrom(65535)
                m = json.loads(data.decode("utf-8"))
            except socket.timeout:
                continue
            except (OSError, ValueError):
                if self.stop.wait(0.05):
                    return
                continue
            if (not isinstance(m, dict) or m.get("app") != "ferry" or m.get("id") == self.me["id"]
                    or m.get("type") not in ("announce", "reply") or not isinstance(m.get("port"), int)):
                continue
            pid = str(m["id"])
            if self.verbose and (pid not in self.peers or not self._fresh(self.peers[pid])):
                log(f"[beacon] {m.get('name')!r} ({m.get('platform')}) at {ip}:{m['port']} id={pid}")
            self.peers[pid] = {"id": pid, "name": str(m.get("name", "")), "platform": str(m.get("platform", "")),
                               "ip": ip, "port": m["port"], "seen": time.monotonic()}
            if m["type"] == "announce":
                try:
                    self.sock.sendto(json.dumps(dict(self.me, type="reply")).encode(), (ip, UDP_PORT))
                except OSError:
                    pass

    @staticmethod
    def _fresh(p): return time.monotonic() - p["seen"] < PEER_TTL
    def alive(self): return [p for p in list(self.peers.values()) if self._fresh(p)]

    def close(self):
        self.stop.set()
        self.sock.close()


def find_peer(match, myname, seconds=6.0):
    """Listen to beacons for up to `seconds`; return the first live peer for which match(peer) is true."""
    b = Beacon(str(uuid.uuid4()), myname, 0).start()
    try:
        t_end = time.monotonic() + seconds
        while time.monotonic() < t_end:
            p = next((p for p in b.alive() if match(p)), None)
            if p:
                return p
            time.sleep(0.2)
    finally:
        b.close()
    return None


def bonjour_browse(seconds):
    """Browse + resolve _ferry._tcp via macOS dns-sd. Returns list of dicts."""
    if not shutil.which("dns-sd"):
        return []
    def run(args, t):
        try:
            return subprocess.run(["dns-sd"] + args, capture_output=True, timeout=t).stdout
        except subprocess.TimeoutExpired as e:
            return e.output or b""
    names, found = [], []
    for line in run(["-B", "_ferry._tcp", "local."], seconds).decode("utf-8", "replace").splitlines():
        m = re.search(r"\sAdd\s+\d+\s+\d+\s+\S+\s+_ferry\._tcp\.\s+(.*)$", line)
        if m and m.group(1) not in names:
            names.append(m.group(1))
    for n in names:
        out = run(["-L", n, "_ferry._tcp", "local."], 1.5).decode("utf-8", "replace")
        m = re.search(r"can be reached at (\S+):(\d+)", out)
        txt = {}
        for line in out.splitlines():
            if re.match(r"^\s+\w+=", line) and not txt:
                txt = {k: re.sub(r"\\(.)", r"\1", v) for k, v in re.findall(r"(\w+)=((?:\\.|[^ \\])*)", line)}
        found.append({"instance": n, "host": m.group(1) if m else "?", "port": int(m.group(2)) if m else 0, **txt})
    return found


# ---------------------------------------------------------------- receiver: naming
def sanitize(name):
    parts = []
    for c in str(name).split("/"):
        if c in ("", ".", ".."):
            continue
        c = "".join("_" if ch in "\\:" or ord(ch) < 32 or ord(ch) == 127 else ch for ch in c)
        c = c.encode("utf-8", "replace")[:200].decode("utf-8", "ignore")
        if c not in ("", ".", ".."):
            parts.append(c)
    return parts or ["file"]


def unique(d, name, is_dir=False):
    if not os.path.lexists(os.path.join(d, name)):
        return name
    stem, ext = (name, "") if is_dir else os.path.splitext(name)
    i = 1
    while os.path.lexists(os.path.join(d, f"{stem} ({i}){ext}")):
        i += 1
    return f"{stem} ({i}){ext}"


# ---------------------------------------------------------------- receiver: v1.1 resume state
class Partial:
    """Resume state of one v1.1 transfer, keyed by (senderId, transferId), kept for 7 days in
    <dir>/.ferry-partial/<transferId>/ as state.json + one sparse "<i>.part" file per offered file.

    A chunk is marked complete only after its bytes were written with os.pwrite, and checkpoint()
    fsyncs the data before it persists the chunk map, so state.json never claims bytes not on disk."""

    def __init__(self, root, tid, state):
        self.path = os.path.join(root, PARTIAL_DIR, tid)
        self.state, self.cs, self.files = state, state["chunkSize"], state["files"]
        self.sizes = [f["size"] for f in self.files]
        self.bits = [ranges_to_bits(r, n_chunks(sz, self.cs)) for sz, r in zip(self.sizes, state["have"])]
        self.lock = threading.Lock()
        self.fds, self.dirty = [], set()

    @staticmethod
    def _summary(offer):
        return [{"name": str(f.get("name", "")), "size": f["size"]} for f in offer["files"]]

    @classmethod
    def find(cls, root, offer, tid, cs):
        """The saved partial for this exact offer, or None (a stale/mismatching one is deleted)."""
        path = os.path.join(root, PARTIAL_DIR, tid)
        try:
            with open(os.path.join(path, "state.json"), encoding="utf-8") as f:
                st = json.load(f)
            if (st["senderId"] == offer.get("senderId") and st["chunkSize"] == cs
                    and st["files"] == cls._summary(offer) and len(st["have"]) == len(st["files"])
                    and time.time() - st["updated"] < PARTIAL_TTL):
                return cls(root, tid, st)
        except (OSError, ValueError, KeyError, TypeError):
            pass
        shutil.rmtree(path, ignore_errors=True)
        return None

    @classmethod
    def new(cls, root, offer, tid, cs):
        now = time.time()
        return cls(root, tid, {"senderId": offer.get("senderId"), "senderName": offer.get("senderName"),
                               "transferId": tid, "chunkSize": cs, "files": cls._summary(offer),
                               "have": [[] for _ in offer["files"]], "accepted": False,
                               "created": now, "updated": now})

    @property
    def total(self): return sum(self.sizes)
    def have_bytes(self): return chunk_bytes(self.sizes, self.bits, self.cs)
    def missing(self): return sum(b.count(0) for b in self.bits)
    def have(self):
        return [{"index": i, "ranges": r} for i, b in enumerate(self.bits) if (r := bits_to_ranges(b))]

    def expected_length(self, i, c):
        """Exact byte length of chunk c of file i, or None if (i, c) is out of range."""
        if not (is_int(i) and is_int(c) and 0 <= i < len(self.sizes) and 0 <= c < len(self.bits[i])):
            return None
        return chunk_len(self.sizes[i], self.cs, c)

    def start(self):
        """Open (create) the sparse part files for writing."""
        os.makedirs(self.path, exist_ok=True)
        for i, size in enumerate(self.sizes):
            fd = os.open(self._part(i), os.O_RDWR | os.O_CREAT, 0o644)
            if os.fstat(fd).st_size != size:
                self.bits[i] = bytearray(len(self.bits[i]))    # data missing/foreign: receive it again
                os.ftruncate(fd, size)                          # sparse: no blocks allocated yet
            self.fds.append(fd)

    def write(self, i, offset, data):
        pwrite_all(self.fds[i], data, offset)

    def mark(self, i, c):
        with self.lock:
            self.bits[i][c] = 1
            self.dirty.add(i)

    def checkpoint(self):
        """fsync written data, then atomically persist state.json."""
        with self.lock:
            have = [bits_to_ranges(b) for b in self.bits]
            dirty, self.dirty = self.dirty, set()
        for i in dirty:
            if self.fds:
                os.fsync(self.fds[i])
        self.state.update(have=have, updated=time.time())
        os.makedirs(self.path, exist_ok=True)
        tmp = os.path.join(self.path, "state.json.tmp")
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.state, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, os.path.join(self.path, "state.json"))

    def finalize(self, place):
        """Every chunk is here: move each part file to place(name, tops) and drop the partial dir."""
        for fd in self.fds:
            os.fsync(fd)
        self.close()
        tops, saved = {}, []
        for i, f in enumerate(self.files):
            target = place(f["name"], tops)
            open(target, "xb").close()          # claim the name exclusively: never overwrite
            try:
                os.replace(self._part(i), target)
            except OSError:
                os.remove(target)
                raise
            saved.append(target)
        shutil.rmtree(self.path, ignore_errors=True)
        try:
            os.rmdir(os.path.dirname(self.path))       # drop .ferry-partial itself once empty
        except OSError:
            pass
        return saved

    def close(self):
        for fd in self.fds:
            os.close(fd)
        self.fds = []

    def discard(self):
        self.close()
        shutil.rmtree(self.path, ignore_errors=True)

    def _part(self, i): return os.path.join(self.path, f"{i}.part")


def purge_expired(root):
    """Delete resume state older than 7 days. Returns the removed transferIds."""
    base, gone = os.path.join(root, PARTIAL_DIR), []
    try:
        names = os.listdir(base)
    except OSError:
        return gone
    for n in names:
        p = os.path.join(base, n)
        try:
            with open(os.path.join(p, "state.json"), encoding="utf-8") as f:
                updated = float(json.load(f)["updated"])
        except (OSError, ValueError, KeyError, TypeError):
            try:
                updated = os.path.getmtime(p)
            except OSError:
                continue
        if time.time() - updated > PARTIAL_TTL:
            shutil.rmtree(p, ignore_errors=True)
            gone.append(n)
    return gone


class Session:
    """Runtime side of an accepted v1.1 transfer: what data connections join via the session token."""
    def __init__(self, partial, prog):
        self.token = secrets.token_hex(16)
        self.partial, self.prog = partial, prog
        self.cond = threading.Condition()
        self.active, self.joins, self.socks, self.joinable = 0, 0, set(), True
        self.received, self.last = 0, time.monotonic()

    def join(self, conn):
        with self.cond:
            if not self.joinable:
                return False
            self.active += 1
            self.joins += 1
            self.socks.add(conn)
            return True

    def leave(self, conn):
        with self.cond:
            self.active -= 1
            self.socks.discard(conn)
            self.cond.notify_all()

    def got(self, n):
        with self.cond:
            self.received += n
            self.last = time.monotonic()
        self.prog.add(n)

    def drain(self, wait):
        """Refuse new joins, give joined connections `wait` s to finish on their own, then cut them."""
        with self.cond:
            self.joinable = False
            if not self.cond.wait_for(lambda: self.active == 0, wait):
                for s in list(self.socks):
                    shut(s)
                self.cond.wait_for(lambda: self.active == 0, 5)


# ---------------------------------------------------------------- receiver
class Receiver:
    def __init__(self, outdir, port=TCP_PORT, auto=False, host="0.0.0.0", quiet=False,
                 streams=DEFAULT_STREAMS, legacy=False):
        self.dir, self.auto, self.quiet = os.path.abspath(outdir), auto, quiet
        self.streams = max(1, min(MAX_STREAMS, streams))
        self.legacy = legacy                # --v1: ignore caps, plain v1 only
        os.makedirs(self.dir, exist_ok=True)
        purge_expired(self.dir)
        self.srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tune(self.srv)
        try:
            self.srv.bind((host, port))
        except OSError:
            self.srv.bind((host, 0))
        self.srv.listen(16)
        self.port = self.srv.getsockname()[1]
        self.busy = threading.Lock()        # one transfer (and one prompt) at a time
        self.current = (None, None)         # (key, control conn) of the transfer holding `busy`
        self.sessions = {}                  # token -> Session (v1.1)
        self.history = []                   # [{"ip","sender","files":[paths],"text", ...}]

    def _say(self, *a):
        self.quiet or log(*a)

    def serve_forever(self):
        while True:
            conn, (ip, _) = self.srv.accept()
            threading.Thread(target=self.handle, args=(conn, ip), daemon=True).start()

    def handle(self, conn, ip):
        with conn:
            try:
                self._handle(conn, ip)
            except Exception as e:
                self._say(f"\n[receive] transfer from {ip} failed: {explain(e, 'sender ' + ip)}")

    def _handle(self, conn, ip):
        tune(conn)
        conn.settimeout(30)
        hdr = recv_exact(conn, 5, "reading the protocol header")
        if hdr[:4] != MAGIC or hdr[4] != VERSION:
            send_frame(conn, {"type": "response", "accepted": False, "reason": "version"})
            return
        first = read_frame(conn, "reading the first message")
        if first.get("type") == "join" and not self.legacy:
            self._data_conn(conn, ip, first)
        else:
            self._offer(conn, ip, first)

    # -- offers
    def _v11_params(self, offer):
        """(transferId, chunkSize) if this offer can use the v1.1 flow, else (None, None)."""
        tid, cs = offer.get("transferId"), offer.get("chunkSize")
        if (self.legacy or "multistream" not in (offer.get("caps") or []) or not offer.get("files")
                or not isinstance(tid, str) or not TID_RE.fullmatch(tid)
                or not is_int(cs) or not MIN_CHUNK <= cs <= MAX_CHUNK):
            return None, None
        return tid, cs

    def _acquire(self, key):
        if self.busy.acquire(blocking=False):
            return True
        old_key, old_conn = self.current
        if key is not None and key == old_key:
            # The same transfer is re-offered: the sender reconnected after a drop we have not
            # noticed yet. Kill the stale control connection; its teardown keeps the partial data.
            self._say("\n[receive] same transfer re-offered: dropping the stale connection")
            shut(old_conn)
            return self.busy.acquire(timeout=20)
        return False

    def _offer(self, conn, ip, offer):
        files = offer.get("files") or []
        if offer.get("type") != "offer" or not isinstance(files, list) or not all(
                isinstance(f, dict) and is_int(f.get("size")) and f["size"] >= 0 for f in files):
            send_frame(conn, {"type": "response", "accepted": False, "reason": "error"})
            return
        tid, cs = self._v11_params(offer)
        key = (str(offer.get("senderId")), tid) if tid else None
        if not self._acquire(key):
            send_frame(conn, {"type": "response", "accepted": False, "reason": "busy"})
            return
        try:
            self.current = (key, conn)
            purge_expired(self.dir)
            if tid:
                self._receive_v11(conn, ip, offer, tid, cs)
            else:
                self._receive_v1(conn, ip, offer)
        finally:
            self.current = (None, None)
            self.busy.release()

    def ask(self, offer, ip):
        files = offer.get("files") or []
        what = (f"{len(files)} file(s), {sum(f['size'] for f in files) / 1e6:.1f} MB"
                if files else "text")
        print(f"\nIncoming {what} from {offer.get('senderName')!r} ({offer.get('platform')}, {ip})", flush=True)
        for f in files[:20]:
            print(f"   {f.get('name')}  ({f['size']} B)")
        print("Accept? [y/N] (120 s) ", end="", flush=True)
        if not select.select([sys.stdin], [], [], 120)[0]:
            return "timeout"
        return "yes" if sys.stdin.readline().strip().lower() in ("y", "yes") else "declined"

    def _target(self, name, tops):
        parts = sanitize(name)
        if len(parts) == 1:
            return os.path.join(self.dir, unique(self.dir, parts[0]))
        if parts[0] not in tops:                     # top-level folder resolved once per transfer
            tops[parts[0]] = unique(self.dir, parts[0], is_dir=True)
        d = os.path.join(self.dir, tops[parts[0]], *parts[1:-1])
        os.makedirs(d, exist_ok=True)
        return os.path.join(d, unique(d, parts[-1]))

    # -- v1: one connection, files back to back
    def _receive_v1(self, conn, ip, offer):
        files, text = offer.get("files") or [], offer.get("text")
        verdict = "yes" if self.auto else self.ask(offer, ip)
        if verdict != "yes":
            send_frame(conn, {"type": "response", "accepted": False, "reason": verdict})
            return
        send_frame(conn, {"type": "response", "accepted": True})
        entry = {"ip": ip, "sender": offer.get("senderName"), "files": [], "text": None, "mode": "v1"}
        if files:
            entry["files"] = self._receive_files(conn, files, offer.get("senderName") or ip)
        else:
            entry["text"] = text
            if not self.quiet:
                kind = "link" if re.fullmatch(r"https?://\S+", str(text or "").strip()) else "text"
                print(f"[receive] {kind} from {offer.get('senderName')} ({ip}):\n{text}", flush=True)
        self.history.append(entry)
        send_frame(conn, {"type": "done", "ok": True})

    def _receive_files(self, conn, files, who):
        conn.settimeout(60)
        buf = bytearray(BUF)
        mv = memoryview(buf)
        prog = Progress(sum(f["size"] for f in files), f"[receive] {who}", self.quiet)
        tops, saved = {}, []
        for f in files:
            path = self._target(f.get("name", ""), tops)
            out = open(path, "xb")                  # exclusive create: never overwrite
            try:
                with out:
                    left = f["size"]
                    while left:
                        n = conn.recv_into(mv, min(BUF, left))
                        if n == 0:
                            raise PeerClosed(f"connection closed by the sender after {f['size'] - left} of "
                                             f"{f['size']} bytes of {f.get('name')!r}")
                        out.write(mv[:n])
                        left -= n
                        prog.add(n)
                    out.flush()
                    os.fsync(out.fileno())
            except BaseException:
                os.remove(path)                      # v1: drop the partial file
                prog.finish()
                raise
            saved.append(path)
        prog.finish()
        self._say(f"[receive] saved {len(saved)} file(s), {prog.done / 1e6:.1f} MB in "
                  f"{prog.elapsed():.2f} s = {prog.rate():.1f} MB/s -> {self.dir}")
        return saved

    # -- v1.1: control connection + parallel data connections, resumable
    def _receive_v11(self, conn, ip, offer, tid, cs):
        who = offer.get("senderName") or ip
        part = Partial.find(self.dir, offer, tid, cs)
        if part and part.state.get("accepted"):
            verdict = "yes"
            self._say(f"\n[receive] Resuming… transfer from {who!r}: {part.have_bytes() / 1e6:.1f} of "
                      f"{part.total / 1e6:.1f} MB already here")
        else:
            verdict = "yes" if self.auto else self.ask(offer, ip)
        if verdict != "yes":
            if part and verdict == "declined":
                part.discard()                       # explicit decline drops resume state
            send_frame(conn, {"type": "response", "accepted": False, "reason": verdict})
            return
        resumed = part is not None
        part = part or Partial.new(self.dir, offer, tid, cs)
        part.state["accepted"] = True
        part.start()
        part.checkpoint()                            # remember the acceptance before any data
        skipped = part.have_bytes()
        sess = Session(part, Progress(part.total - skipped, f"[receive] {who}", self.quiet))
        self.sessions[sess.token] = sess
        paths, error = None, None
        try:
            send_frame(conn, {"type": "response", "accepted": True, "caps": CAPS, "session": sess.token,
                              "streams": self.streams, "have": part.have()})
            paths = self._run_session(conn, sess)
        except (OSError, ValueError) as e:
            error = e
        finally:
            self.sessions.pop(sess.token, None)
            sess.drain(5)
            sess.prog.finish()
            if paths is None:                        # failed or incomplete: keep everything for resume
                part.checkpoint()
                part.close()
        if error is not None:
            self._say(f"[receive] transfer from {who!r} interrupted: {explain(error, 'sender ' + ip)}; kept "
                      f"{part.have_bytes() / 1e6:.1f} of {part.total / 1e6:.1f} MB for resume")
            return
        if paths is None:
            return
        self.history.append({"ip": ip, "sender": offer.get("senderName"), "files": paths, "text": None,
                             "mode": "multistream", "bytes": sess.received, "skipped": skipped,
                             "resumed": resumed, "streams": sess.joins})
        self._say(f"[receive] saved {len(paths)} file(s): {sess.received / 1e6:.1f} MB this session"
                  + (f" + {skipped / 1e6:.1f} MB resumed" if skipped else "")
                  + f" in {sess.prog.elapsed():.2f} s = {sess.prog.rate():.1f} MB/s over "
                  f"{sess.joins} stream(s) -> {self.dir}")

    def _run_session(self, conn, sess):
        """Control connection: idle until 'complete', then verify and finalize. Paths, or None if incomplete."""
        part, last_ckpt = sess.partial, time.monotonic()
        while True:
            if select.select([conn], [], [], 1.0)[0]:
                conn.settimeout(30)
                if read_frame(conn, "waiting for 'complete'").get("type") == "complete":
                    break
            now = time.monotonic()
            if now - sess.last > IDLE_TIMEOUT:
                raise TimeoutError(f"no data from the sender for {IDLE_TIMEOUT} s")
            if now - last_ckpt >= 2:
                part.checkpoint()
                last_ckpt = now
        sess.drain(60)       # the sender ended every stream before 'complete'; let the last chunks land
        part.checkpoint()
        missing = part.missing()
        if missing:
            send_frame(conn, {"type": "done", "ok": False, "reason": "incomplete"})
            self._say(f"\n[receive] incomplete: {missing} chunk(s) missing; partial kept for resume")
            return None
        try:
            paths = part.finalize(self._target)
        except OSError as e:
            send_frame(conn, {"type": "done", "ok": False, "reason": f"could not save files: {e}"})
            raise
        send_frame(conn, {"type": "done", "ok": True})
        return paths

    def _data_conn(self, conn, ip, join):
        sess = self.sessions.get(join.get("session"))
        if not sess or not sess.join(conn):
            self._say(f"\n[receive] {ip}: data connection for an unknown or finished session; closing it")
            return
        part = sess.partial
        try:
            conn.settimeout(60)
            mv = memoryview(bytearray(BUF))
            while True:
                m = read_frame(conn, "waiting for the next chunk")
                if m.get("type") == "end":
                    return
                i, c, n = m.get("index"), m.get("chunk"), m.get("length")
                want = part.expected_length(i, c) if m.get("type") == "chunk" else None
                if want is None or not is_int(n) or n != want:
                    raise ProtocolError(f"rejected chunk index={i} chunk={c} length={n}: "
                                        + ("out of range" if want is None else f"expected length {want}"))
                offset, left = c * part.cs, n
                while left:
                    k = min(BUF, left)
                    recv_into_exact(conn, mv, k, "receiving chunk data")
                    part.write(i, offset, mv[:k])
                    offset += k
                    left -= k
                    sess.got(k)
                part.mark(i, c)                      # only after every byte of it was written
        except (OSError, ValueError) as e:
            self._say(f"\n[receive] data connection from {ip} closed: {explain(e, 'sender ' + ip)}")
        finally:
            sess.leave(conn)


# ---------------------------------------------------------------- sender
def collect(paths):
    """-> [(wire_name, local_path)]; directories recurse under their basename."""
    items = []
    for p in paths:
        p = os.path.abspath(p)
        if os.path.isdir(p):
            base = os.path.basename(p.rstrip(os.sep)) or "folder"
            for root, dirs, fnames in os.walk(p):
                dirs.sort()
                for fn in sorted(fnames):
                    full = os.path.join(root, fn)
                    if fn != ".DS_Store" and os.path.isfile(full):
                        items.append((base + "/" + os.path.relpath(full, p).replace(os.sep, "/"), full))
        elif os.path.isfile(p):
            items.append((os.path.basename(p), p))
        else:
            raise SystemExit(f"not a file or directory: {p}")
    return items


def file_list(items):
    """[(wire_name, path)] -> [(wire_name, path, size, mtime_ms)]"""
    out = []
    for w, p in items:
        st = os.stat(p)
        out.append((w, p, st.st_size, st.st_mtime_ns // 1_000_000))
    return out


def default_sender_id():
    """Stable per machine, so re-running the same send produces the same transferId (resume)."""
    return str(uuid.uuid5(uuid.NAMESPACE_DNS, socket.gethostname() + ".ferry-cli"))


class Budget:
    """--fail-after: let N payload bytes through, then kill every socket of the transfer at once
    (no goodbye) to simulate a Wi-Fi drop."""
    def __init__(self, limit):
        self.limit, self.left, self.tripped = limit, limit, False
        self.lock, self.socks = threading.Lock(), []

    def watch(self, s):
        with self.lock:
            self.socks.append(s)

    def take(self, n):
        """How many of the next n bytes may still be sent; raises SimulatedDrop once exhausted."""
        with self.lock:
            if self.left <= 0:
                if not self.tripped:
                    self.tripped = True
                    for s in self.socks:
                        shut(s)
                raise SimulatedDrop(f"--fail-after: simulated network drop after sending {self.limit} bytes")
            k = min(n, self.left)
            self.left -= k
            return k


class Result:
    """Outcome of one send attempt."""
    def __init__(self):
        self.ok, self.mode, self.reason = False, None, None
        self.total = self.sent = self.skipped = self.streams = 0
        self.secs = self.wire_secs = 0.0     # wire_secs: until the last byte was handed to TCP
        self.connected = self.retryable = False


def send(host, port, items=(), text=None, name=None, ident=None, quiet=False,
         streams=DEFAULT_STREAMS, legacy=False, budget=None, retrying=False):
    """One transfer attempt of [(wire_name, path)] or a text offer. Returns a Result; network
    problems are reported in it (retryable=True), never raised."""
    res = Result()
    sized = file_list(items)
    ident = ident or default_sender_id()
    offer = {"type": "offer", "senderId": ident,
             "senderName": name or socket.gethostname(), "platform": "cli",
             "files": [{"name": w, "size": sz, "mime": mimetypes.guess_type(w)[0]} for w, _, sz, _ in sized],
             "totalSize": sum(sz for _, _, sz, _ in sized), "text": None if sized else text}
    if sized and not legacy:
        offer.update(caps=CAPS, transferId=transfer_id(ident, [(w, sz, mt) for w, _, sz, mt in sized]),
                     chunkSize=CHUNK_SIZE)
    res.total = offer["totalSize"]
    try:
        with socket.create_connection((host, port), timeout=10) as s:
            res.connected = True
            tune(s)
            budget and budget.watch(s)
            s.sendall(MAGIC + bytes([VERSION]))
            send_frame(s, offer)
            if not quiet:
                log(f"[send] offered {f'{len(sized)} file(s)' if sized else 'text'} to {host}:{port}, waiting...")
            s.settimeout(130)
            resp = read_frame(s, "waiting for the receiver to accept")
            if not resp.get("accepted"):
                res.reason = f"rejected: {resp.get('reason')}"
                res.retryable = retrying and resp.get("reason") == "busy"
                return res
            if (sized and not legacy and "multistream" in (resp.get("caps") or [])
                    and isinstance(resp.get("session"), str)):
                done = _send_multistream(s, host, port, resp, sized, streams, budget, res, quiet)
            else:
                done = _send_sequential(s, sized, budget, res, quiet)
    except (OSError, ValueError) as e:
        if budget and budget.tripped:
            e = SimulatedDrop(f"--fail-after: simulated network drop after sending {budget.limit} bytes")
        res.reason = explain(e, f"{host}:{port}")
        res.retryable = isinstance(e, OSError)
        return res
    res.ok = bool(done.get("ok"))
    if not res.ok:
        res.reason = f"receiver reported failure: {done.get('reason')}"
        res.retryable = done.get("reason") == "incomplete"      # missing chunks: a retry resumes
    elif not quiet:
        log(f"[send] done" + ("" if not sized else
            f": {res.sent / 1e6:.1f} MB in {res.secs:.2f} s = {res.sent / 1e6 / max(res.secs, 1e-9):.1f} MB/s"
            + (f" over {res.streams} stream(s)" if res.mode == "multistream" else " (v1 sequential)")
            + (f"; {res.skipped / 1e6:.1f} MB skipped (already on the receiver)" if res.skipped else "")))
    return res


def _send_sequential(s, sized, budget, res, quiet):
    """v1: all file bytes back to back on the one connection."""
    res.mode = "v1" if sized else "text"
    s.settimeout(60)
    prog = Progress(res.total, "[send]", quiet)
    try:
        for _, path, size, _ in sized:
            with open(path, "rb") as f:
                pos = 0
                while pos < size:
                    want = min(SEND_CHUNK, size - pos)
                    n = s.sendfile(f, pos, budget.take(want) if budget else want)
                    if n == 0:
                        raise IOError(f"{path} shrank while sending")
                    pos += n
                    prog.add(n)
        res.wire_secs = prog.elapsed()
        s.settimeout(300)
        return read_frame(s, "waiting for DONE")
    finally:
        prog.finish()
        res.sent, res.secs = prog.done, prog.elapsed()


def _control_closed(ctrl):
    try:
        return ctrl.recv(1, socket.MSG_PEEK) == b""
    except BlockingIOError:
        return False
    except OSError:
        return True


def _send_multistream(ctrl, host, port, resp, sized, want_streams, budget, res, quiet):
    """v1.1: missing chunks go through a shared queue drained by N parallel data connections."""
    cs = CHUNK_SIZE
    sizes = [sz for _, _, sz, _ in sized]
    have = [bytearray(n_chunks(sz, cs)) for sz in sizes]
    for h in resp.get("have") or []:
        if isinstance(h, dict) and is_int(h.get("index")) and 0 <= h["index"] < len(sized):
            have[h["index"]] = ranges_to_bits(h.get("ranges"), len(have[h["index"]]))
    jobs = collections.deque((i, c) for i, bits in enumerate(have) for c, b in enumerate(bits) if not b)
    res.skipped = chunk_bytes(sizes, have, cs)
    offered = resp.get("streams") if is_int(resp.get("streams")) else 1
    nstreams = min(max(1, min(offered, want_streams, MAX_STREAMS)), len(jobs))
    res.mode, res.streams = "multistream", nstreams
    if res.skipped and not quiet:
        log(f"[send] resuming: receiver already has {res.skipped / 1e6:.1f} MB "
            f"({sum(map(sum, have))} chunks); sending the remaining {(res.total - res.skipped) / 1e6:.1f} MB")
    prog = Progress(res.total - res.skipped, f"[send] x{nstreams}", quiet)
    lock, stop, errors, socks = threading.Lock(), threading.Event(), [], []

    def abort(e):
        with lock:
            errors.append(e)
            stop.set()
            for s in socks:
                shut(s)

    def next_job():
        with lock:
            return jobs.popleft() if jobs and not stop.is_set() else None

    def worker():
        try:
            with socket.create_connection((host, port), timeout=10) as s:
                with lock:
                    socks.append(s)
                    if stop.is_set():
                        return
                tune(s)
                budget and budget.watch(s)
                s.settimeout(60)
                s.sendall(MAGIC + bytes([VERSION]))
                send_frame(s, {"type": "join", "session": resp["session"]})
                f, fi = None, -1
                try:
                    while (job := next_job()) is not None:
                        i, c = job
                        path, size = sized[i][1], sized[i][2]
                        if i != fi:
                            f and f.close()
                            f, fi = open(path, "rb"), i
                        pos, n = c * cs, chunk_len(size, cs, c)
                        send_frame(s, {"type": "chunk", "index": i, "chunk": c, "length": n})
                        end = pos + n
                        while pos < end:
                            want = end - pos
                            k = s.sendfile(f, pos, budget.take(want) if budget else want)
                            if k == 0:
                                raise IOError(f"{path} shrank while sending")
                            pos += k
                            prog.add(k)
                finally:
                    f and f.close()
                if not stop.is_set():
                    send_frame(s, {"type": "end"})
        except Exception as e:
            abort(e)

    finished = threading.Event()

    def watch_control():                             # receiver hanging up mid-transfer stops the streams
        while not finished.is_set():
            if select.select([ctrl], [], [], 0.2)[0]:
                if not finished.is_set() and _control_closed(ctrl):
                    abort(PeerClosed("connection closed by the receiver during the transfer"))
                return

    threads = [threading.Thread(target=worker, daemon=True) for _ in range(nstreams)]
    for t in threads:
        t.start()
    threading.Thread(target=watch_control, daemon=True).start()
    try:
        for t in threads:
            t.join()
        finished.set()
        if errors:
            raise errors[0]
        res.wire_secs = prog.elapsed()
        send_frame(ctrl, {"type": "complete"})
        ctrl.settimeout(300)
        return read_frame(ctrl, "waiting for DONE")
    finally:
        prog.finish()
        res.sent, res.secs = prog.done, prog.elapsed()


def send_with_retry(locate, items=(), text=None, retry=True, fail_after=None, quiet=False, **kw):
    """send(), plus auto-reconnect: after a network failure of a started transfer, retry every 3 s
    for up to 2 min, re-locating the peer each time (resumes via the same transferId).
    locate() -> (host, port), raises LookupError if the peer cannot be found right now."""
    say = (lambda *a: None) if quiet else log
    host, port = locate()
    res = send(host, port, items, text, quiet=quiet, budget=Budget(fail_after) if fail_after else None, **kw)
    if res.ok or not (retry and res.retryable and res.connected):
        return res
    give_up, attempt = time.monotonic() + RETRY_FOR, 1
    while time.monotonic() < give_up:
        attempt += 1
        say(f"[send] {res.reason}")
        say(f"[send] Reconnecting… in {RETRY_EVERY:.0f} s (attempt {attempt}, "
            f"giving up in {give_up - time.monotonic():.0f} s)")
        time.sleep(RETRY_EVERY)
        try:
            host, port = locate()
        except LookupError as e:
            res.reason = str(e)
            continue
        res = send(host, port, items, text, quiet=quiet, retrying=True, **kw)
        if res.ok or not res.retryable:
            return res
    say(f"[send] Paused: could not reconnect within {RETRY_FOR:.0f} s. Run the same command again to "
        "resume (the receiver keeps partial data for 7 days).")
    return res


# ---------------------------------------------------------------- selftest
def selftest():
    tmp = tempfile.mkdtemp(prefix="ferry-selftest-")
    src = os.path.join(tmp, "src")
    fails, sha_cache = [], {}
    me = os.path.abspath(__file__)

    def check(cond, msg):
        print(f"  [{'PASS' if cond else 'FAIL'}] {msg}", flush=True)
        cond or fails.append(msg)

    def mk(rel, size=None, data=None):
        path = os.path.join(src, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data or b"")
            for n in range(size or 0, 0, -BUF):
                f.write(os.urandom(min(BUF, n)))
        return path

    def sha(path):
        h = hashlib.sha256()
        with open(path, "rb") as f:
            while chunk := f.read(BUF):
                h.update(chunk)
        return h.hexdigest()

    def src_sha(path):
        if path not in sha_cache:
            sha_cache[path] = sha(path)
        return sha_cache[path]

    def receiver(sub, **kw):
        d = os.path.join(tmp, sub)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "dup.txt"), "wb") as f:
            f.write(b"pre-existing")
        rx = Receiver(d, port=0, host="127.0.0.1", quiet=True, **{"auto": True, **kw})
        threading.Thread(target=rx.serve_forever, daemon=True).start()
        return rx

    def partials(rx):
        p = os.path.join(rx.dir, PARTIAL_DIR)
        return sorted(os.listdir(p)) if os.path.isdir(p) else []

    def idle(rx, timeout=15):
        """Wait until the receiver finished tearing down its current transfer."""
        if rx.busy.acquire(timeout=timeout):
            rx.busy.release()

    def at(rx): return lambda: ("127.0.0.1", rx.port)

    try:
        print(f"selftest: dir {tmp}")
        print("  generating test files (300 MiB, 64 MiB, 1 GiB random)...", flush=True)
        long_name = "é" * 300 + ".txt"                 # 600+ bytes UTF-8
        cases = [  # (wire name, local path, expected path relative to the receive dir)
            ("empty.bin", mk("empty.bin", data=b""), "empty.bin"),
            ("proj/a.txt", mk("proj/a.txt", data=b"hello ferry\n"), "proj/a.txt"),
            ("proj/sub/b.bin", mk("proj/sub/b.bin", 3 * BUF + 17), "proj/sub/b.bin"),
            ("big.bin", mk("big.bin", 300 * BUF), "big.bin"),
            ("../../evil.txt", mk("evil.txt", data=b"nope"), "evil.txt"),
            ("dup.txt", mk("dupA.txt", data=b"A" * 1000), "dup (1).txt"),
            ("dup.txt", mk("dupB.txt", data=b"B" * 2000), "dup (2).txt"),
            ("bad:na\\me\x01.txt", mk("bad.txt", data=b"bad"), "bad_na_me_.txt"),
            ("/../.././", mk("nothing.bin", data=b"x"), "file"),
            (long_name, mk("long.txt", data=b"long"), "é" * 100),
        ]
        items = [(w, p) for w, p, _ in cases]
        big = cases[3][1]
        mid = mk("mid.bin", 64 * BUF + 12345)
        mid2 = mk("mid2.bin", 64 * BUF + 777)
        gig = mk("gig.bin", 1024 * BUF)

        def verify_cases(rx, label, per_file):
            saved = rx.history[-1]["files"] if rx.history else []
            check(len(saved) == len(cases), f"{label}: receiver saved {len(saved)}/{len(cases)} files")
            bad = []
            for (w, p, exp), got in zip(cases, saved):
                rel = os.path.relpath(got, rx.dir)
                good = rel == exp and src_sha(p) == sha(got)
                if per_file:
                    check(good, f"{w!r:.40} -> {rel!r:.40} sha256 match")
                elif not good:
                    bad.append(f"{w!r}->{rel!r}")
            if not per_file:
                check(not bad and len(saved) == len(cases),
                      f"{label}: all {len(cases)} files byte-exact (sha256) with v1 names/collisions {bad or ''}")
            check(all(os.path.realpath(g).startswith(os.path.realpath(rx.dir) + os.sep) for g in saved),
                  f"{label}: no file escaped the receive folder")
            check(not os.path.exists(os.path.join(tmp, "evil.txt")), f"{label}: '../' traversal blocked")
            check(len(os.path.basename(saved[-1]).encode()) <= 200 if saved else False,
                  f"{label}: long name trimmed to <=200 bytes")
            with open(os.path.join(rx.dir, "dup.txt"), "rb") as f:
                check(f.read() == b"pre-existing", f"{label}: pre-existing dup.txt untouched")

        # ------------------------------------------------------------ 1
        print("[1] v1 sender (--v1) -> v1.1 receiver: original v1 cases")
        rx = receiver("rx-v11-a")
        r = send("127.0.0.1", rx.port, items, name="selftest", quiet=True, legacy=True)
        check(r.ok and r.mode == "v1", "transfer 1 (10 files incl. 0-byte, nested, 300 MiB, traversal, collisions) DONE ok, v1 sequential")
        verify_cases(rx, "v1", per_file=True)
        print(f"  loopback throughput (v1 sequential): {r.sent / 1e6:.1f} MB in {r.secs:.2f} s = {r.sent / 1e6 / r.secs:.1f} MB/s")
        r = send("127.0.0.1", rx.port, collect([os.path.join(src, "proj")]), name="selftest", quiet=True, legacy=True)
        rels = sorted(os.path.relpath(g, rx.dir) for g in rx.history[-1]["files"])
        check(r.ok and rels == ["proj (1)/a.txt", "proj (1)/sub/b.bin"], f"folder send resolves collision once: {rels}")
        check(sha(os.path.join(rx.dir, "proj (1)/sub/b.bin")) == src_sha(os.path.join(src, "proj/sub/b.bin")),
              "folder file sha256 match")
        msg = "héllo 👋 https://example.com/x?y=1"
        r = send("127.0.0.1", rx.port, text=msg, name="selftest", quiet=True)
        check(r.ok and rx.history[-1]["text"] == msg, "text offer delivered intact")
        with socket.create_connection(("127.0.0.1", rx.port), timeout=5) as s:
            s.sendall(MAGIC + bytes([2]))
            resp = read_frame(s)
        check(resp.get("accepted") is False and resp.get("reason") == "version", "wrong version -> reason 'version'")
        check(not partials(rx), "v1 transfers leave no resume state behind")

        # ------------------------------------------------------------ 2
        print("[2] v1.1 sender -> v1.1 receiver: multistream")
        rx2 = receiver("rx-v11-b")
        r = send("127.0.0.1", rx2.port, items, name="selftest", ident=str(uuid.uuid4()), quiet=True)
        h = rx2.history[-1] if rx2.history else {}
        check(r.ok and r.mode == "multistream" and r.streams == 4 and h.get("streams") == 4,
              f"same 10 files DONE ok over {r.streams} parallel data connections (receiver saw {h.get('streams')})")
        verify_cases(rx2, "multistream", per_file=False)
        check(not partials(rx2), "resume state removed after finalize")
        r = send("127.0.0.1", rx2.port, collect([os.path.join(src, "proj")]), name="selftest", quiet=True)
        rels = sorted(os.path.relpath(g, rx2.dir) for g in rx2.history[-1]["files"])
        check(r.ok and r.mode == "multistream" and rels == ["proj (1)/a.txt", "proj (1)/sub/b.bin"],
              f"multistream folder send resolves collision once: {rels}")
        r = send("127.0.0.1", rx2.port, text=msg, name="selftest", quiet=True)
        check(r.ok and r.mode == "text" and rx2.history[-1]["text"] == msg, "text offer to v1.1 receiver uses v1 flow")

        # ------------------------------------------------------------ 3
        print("[3] v1.1 sender -> v1 receiver (--v1): falls back to sequential")
        rx3 = receiver("rx-v1", legacy=True)
        r = send("127.0.0.1", rx3.port, [("mid.bin", mid), ("proj/a.txt", cases[1][1])], name="selftest", quiet=True)
        got = rx3.history[-1]["files"] if rx3.history else []
        check(r.ok and r.mode == "v1" and len(got) == 2 and sha(got[0]) == src_sha(mid)
              and sha(got[1]) == src_sha(cases[1][1]), "v1 receiver ignores caps; v1.1 sender streams sequentially, sha256 match")
        check(not partials(rx3), "v1 receiver keeps no resume state")

        # ------------------------------------------------------------ 4
        print("[4] resume: 300 MiB, connection killed after 120 MiB, then re-sent")
        rx4 = receiver("rx-resume", auto=False)
        asked = []
        rx4.ask = lambda offer, ip: asked.append(offer) or "yes"      # the "human" says yes once
        ident = str(uuid.uuid4())
        r1 = send_with_retry(at(rx4), [("big.bin", big)], ident=ident, fail_after=120 * BUF, retry=False, quiet=True)
        check(not r1.ok and r1.retryable and "simulated" in (r1.reason or ""),
              f"attempt 1 dropped: {r1.reason} (no auto-retry without --retry)")
        idle(rx4)
        tid = transfer_id(ident, [("big.bin", os.path.getsize(big), os.stat(big).st_mtime_ns // 1_000_000)])
        check(partials(rx4) == [tid], f"receiver kept partial state in {PARTIAL_DIR}/{tid}/")
        r2 = send("127.0.0.1", rx4.port, [("big.bin", big)], ident=ident, quiet=True)
        h = rx4.history[-1] if rx4.history else {}
        print(f"  resume: attempt 1 sent {r1.sent / 1e6:.1f} MB before the drop; attempt 2 skipped "
              f"{r2.skipped / 1e6:.1f} MB ({r2.skipped // CHUNK_SIZE} chunks of 4 MiB) and sent only {r2.sent / 1e6:.1f} MB")
        check(r2.ok and r2.skipped >= 100 * BUF and r2.skipped + r2.sent == r2.total,
              f"only the remainder was transferred ({r2.sent} + {r2.skipped} skipped = {r2.total} bytes)")
        check(h.get("resumed") and h.get("bytes") == r2.sent and h.get("skipped") == r2.skipped,
              f"receiver got exactly the remainder ({h.get('bytes')} bytes) and reports it as resumed")
        check(len(asked) == 1, f"resumed offer auto-accepted (user asked {len(asked)} time(s) for 2 offers)")
        check(h.get("files") and sha(h["files"][0]) == src_sha(big), "resumed file sha256 matches source")
        check(not partials(rx4), "resume state removed after finalize")

        # ------------------------------------------------------------ 5
        print("[5] CLI: --sender-id / --fail-after / --retry")
        cli = [sys.executable, "-I", me, "send", "--to", f"127.0.0.1:{rx2.port}", "--sender-id", str(uuid.uuid4())]
        p = subprocess.run(cli + ["--fail-after", "16M", mid], capture_output=True, text=True, timeout=120)
        check(p.returncode != 0 and "simulated network drop" in p.stderr and "Reconnecting" not in p.stderr,
              "CLI --fail-after 16M: drop reported clearly, exit != 0, no auto-retry")
        idle(rx2)
        p = subprocess.run(cli + [mid], capture_output=True, text=True, timeout=120)
        m = re.search(r"resuming: receiver already has ([\d.]+) MB", p.stderr)
        got = rx2.history[-1]["files"][0]
        check(p.returncode == 0 and m and sha(got) == src_sha(mid),
              f"CLI re-run resumes ({m.group(0) if m else 'no resume line'}) and sha256 matches")
        t0 = time.monotonic()
        p = subprocess.run(cli + ["--fail-after", "16M", "--retry", mid2], capture_output=True, text=True, timeout=180)
        got = rx2.history[-1]["files"][0]
        check(p.returncode == 0 and "Reconnecting" in p.stderr and "resuming" in p.stderr and sha(got) == src_sha(mid2),
              f"CLI --fail-after --retry reconnects by itself after {RETRY_EVERY:.0f} s and resumes "
              f"({time.monotonic() - t0:.1f} s total), sha256 match")
        p = subprocess.run([sys.executable, "-I", me, "send", "--to", "127.0.0.1:1", mid], capture_output=True, text=True, timeout=30)
        last = p.stderr.strip().splitlines()[-1] if p.stderr.strip() else ""
        check(p.returncode != 0 and "connection refused" in last and "Traceback" not in p.stderr,
              f"clear error, no traceback: {last!r}")

        # ------------------------------------------------------------ 6
        print("[6] bad chunks are rejected")
        payload = b"0123456789"
        offer = {"type": "offer", "senderId": str(uuid.uuid4()), "senderName": "selftest", "platform": "cli",
                 "files": [{"name": "tiny.bin", "size": len(payload)}], "totalSize": len(payload), "text": None,
                 "caps": CAPS, "transferId": secrets.token_hex(16), "chunkSize": CHUNK_SIZE}

        def control():
            c = socket.create_connection(("127.0.0.1", rx2.port), timeout=10)
            c.sendall(MAGIC + bytes([VERSION]))
            send_frame(c, offer)
            return c, read_frame(c)

        def data(session, frame=None, body=b""):
            d = socket.create_connection(("127.0.0.1", rx2.port), timeout=10)
            d.sendall(MAGIC + bytes([VERSION]))
            send_frame(d, {"type": "join", "session": session})
            if frame:
                send_frame(d, frame)
                d.sendall(body)
            return d

        def closed_by_receiver(d):
            d.settimeout(5)
            try:
                return d.recv(1) == b""
            except (ConnectionResetError, BrokenPipeError):
                return True
            except socket.timeout:
                return False
            finally:
                d.close()

        c, resp = control()
        sid = resp.get("session")
        check(resp.get("accepted") and "multistream" in resp.get("caps", []) and resp.get("have") == []
              and TID_RE.fullmatch(str(sid)) and is_int(resp.get("streams")),
              f"v1.1 response: caps, 32-hex session, streams={resp.get('streams')}, have=[]")
        for label, frame in [("file index out of range", {"index": 1, "chunk": 0, "length": 10}),
                             ("chunk number out of range", {"index": 0, "chunk": 1, "length": 10}),
                             ("negative index", {"index": -1, "chunk": 0, "length": 10}),
                             ("wrong length", {"index": 0, "chunk": 0, "length": 9})]:
            d = data(sid, dict(type="chunk", **frame), payload[:frame["length"]])
            check(closed_by_receiver(d), f"{label} {frame} -> data connection closed")
        check(closed_by_receiver(data("0" * 32)), "join with unknown session -> closed")
        send_frame(c, {"type": "complete"})
        done = read_frame(c)
        c.close()
        check(done == {"type": "done", "ok": False, "reason": "incomplete"}, f"'complete' with chunks missing -> {done}")
        idle(rx2)
        check(offer["transferId"] in partials(rx2), "partial state kept after 'incomplete'")
        c, resp = control()
        d = data(resp.get("session"), {"type": "chunk", "index": 0, "chunk": 0, "length": 10}, payload)
        send_frame(d, {"type": "end"})
        check(closed_by_receiver(d), "valid chunk + 'end' accepted, receiver closes after 'end'")
        send_frame(c, {"type": "complete"})
        done = read_frame(c)
        c.close()
        got = rx2.history[-1]["files"][0]
        with open(got, "rb") as f:
            check(done.get("ok") is True and f.read() == payload and os.path.basename(got) == "tiny.bin",
                  "re-offer, send the right chunk, 'complete' -> DONE ok, bytes exact")

        # ------------------------------------------------------------ 7
        print("[7] resume state expires after 7 days")
        old, fresh = secrets.token_hex(16), secrets.token_hex(16)
        for t, age in ((old, PARTIAL_TTL + 3600), (fresh, 60)):
            d = os.path.join(rx2.dir, PARTIAL_DIR, t)
            os.makedirs(d, exist_ok=True)
            with open(os.path.join(d, "state.json"), "w") as f:
                json.dump({"updated": time.time() - age}, f)
        gone = purge_expired(rx2.dir)
        check(gone == [old] and fresh in partials(rx2), "8-day-old partial purged, 1-minute-old one kept")
        shutil.rmtree(os.path.join(rx2.dir, PARTIAL_DIR, fresh))

        # ------------------------------------------------------------ 8
        print("[8] loopback throughput, 1 GiB, multistream streams=1 vs streams=4 (best of 2 each)")
        print("  (disk write-back is flushed before every run so no run pays for the previous one;")
        print("   'wire' = until the last byte left the sender, 'end-to-end' adds the receiver's fsync before DONE)")
        rx5 = receiver("rx-speed")
        best = {}
        for n in (1, 4, 1, 4):
            os.sync()
            time.sleep(0.5)
            r = send("127.0.0.1", rx5.port, [("gig.bin", gig)], ident=str(uuid.uuid4()), streams=n, quiet=True)
            got = rx5.history[-1]["files"][0] if rx5.history else None
            if n not in best:
                check(r.ok and r.streams == n and got and sha(got) == src_sha(gig), f"streams={n}: DONE ok, sha256 match")
            if r.ok and (n not in best or r.secs < best[n].secs):
                best[n] = r
            got and os.remove(got)
        for n, r in sorted(best.items()):
            print(f"  streams={n}: {r.sent / 1e6:.1f} MB  wire {r.sent / 1e6 / r.wire_secs:7.1f} MB/s  "
                  f"end-to-end {r.sent / 1e6 / r.secs:7.1f} MB/s ({r.secs:.2f} s)")
        if len(best) == 2:
            print(f"  streams=4 / streams=1 end-to-end: x{best[1].secs / best[4].secs:.2f} "
                  "(loopback has no per-flow RTT limit, so one stream already saturates it)")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("SELFTEST " + ("PASSED" if not fails else f"FAILED ({len(fails)} failures)"))
    return 0 if not fails else 1


# ---------------------------------------------------------------- CLI
def parse_size(s):
    m = re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*([kmg]?)(?:i?b)?\s*", s, re.I)
    if not m:
        raise argparse.ArgumentTypeError(f"not a size: {s!r} (e.g. 125829120, 120M, 1.5G)")
    return int(float(m.group(1)) * 1024 ** " kmg".index(m.group(2).lower() or " "))


def parse_uuid(s):
    try:
        return str(uuid.UUID(s))
    except ValueError:
        raise argparse.ArgumentTypeError(f"not a UUID: {s!r}")


def main():
    ap = argparse.ArgumentParser(description="Ferry reference peer (protocol v1 + v1.1 resume/multistream)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("discover").add_argument("--seconds", type=float, default=6)
    r = sub.add_parser("receive")
    r.add_argument("--dir", default="ferry-received"); r.add_argument("--port", type=int, default=TCP_PORT)
    r.add_argument("--auto-accept", action="store_true"); r.add_argument("--name", default=None)
    r.add_argument("--streams", type=int, default=DEFAULT_STREAMS,
                   help=f"max parallel data connections to allow (1-{MAX_STREAMS}, default {DEFAULT_STREAMS})")
    r.add_argument("--v1", action="store_true", help="legacy receiver: ignore v1.1 caps (no resume/multistream)")
    s = sub.add_parser("send")
    s.add_argument("--to", help="IP[:PORT] of the receiver")
    s.add_argument("--name", dest="peer", help="find the receiver by (part of) its name; re-found by id on reconnect")
    s.add_argument("--text"); s.add_argument("--as", dest="myname", default=None, help="our display name")
    s.add_argument("--sender-id", type=parse_uuid, metavar="UUID",
                   help="fixed sender identity (default: stable per machine), e.g. one an app marked trusted")
    s.add_argument("--streams", type=int, default=DEFAULT_STREAMS, metavar="N",
                   help=f"parallel data connections to use, capped by the receiver (default {DEFAULT_STREAMS})")
    s.add_argument("--fail-after", type=parse_size, metavar="BYTES",
                   help="simulate a Wi-Fi drop: kill all sockets after sending this many file bytes "
                        "(K/M/G suffixes = KiB/MiB/GiB); disables auto-retry unless --retry")
    s.add_argument("--retry", action="store_true", help="auto-reconnect even with --fail-after")
    s.add_argument("--v1", action="store_true", help="legacy sender: no caps, sequential v1 stream")
    s.add_argument("paths", nargs="*")
    sub.add_parser("selftest")
    a = ap.parse_args()
    me = f"{socket.gethostname().split('.')[0]} (ferry.py)"

    if a.cmd == "selftest":
        return selftest()
    if a.cmd == "discover":
        bj = {}
        t = threading.Thread(target=lambda: bj.setdefault("r", bonjour_browse(a.seconds)), daemon=True)
        t.start()
        b = Beacon(str(uuid.uuid4()), me, 0, verbose=True).start()
        time.sleep(a.seconds)
        b.close(); t.join(a.seconds + 15)
        print(f"Beacon peers ({len(b.alive())}):")
        for p in b.alive():
            print(f"  {p['name']!r:30} {p['platform']:8} {p['ip']}:{p['port']}  id={p['id']}")
        print(f"Bonjour peers ({len(bj.get('r', []))}):")
        for p in bj.get("r", []):
            print(f"  {p.get('name', p['instance'])!r:30} {p.get('platform', '?'):8} {p['host']}:{p['port']}  id={p.get('id', '?')}")
        return 0
    if a.cmd == "receive":
        ident, name = str(uuid.uuid4()), a.name or me
        rx = Receiver(a.dir, a.port, a.auto_accept, streams=a.streams, legacy=a.v1)
        b = Beacon(ident, name, rx.port, verbose=True).start()
        reg = None
        if shutil.which("dns-sd"):
            reg = subprocess.Popen(["dns-sd", "-R", name, "_ferry._tcp", "local.", str(rx.port), f"id={ident}",
                                    f"name={name}", "platform=cli", "v=1"],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))   # so `kill` also stops the dns-sd child
        print(f"Receiving as {name!r} on TCP {rx.port} -> {rx.dir}  ({'v1 only' if a.v1 else 'v1 + v1.1'}, "
              f"Ctrl-C to stop)", flush=True)
        try:
            rx.serve_forever()
        except (KeyboardInterrupt, SystemExit):
            pass
        finally:
            b.close()
            reg and reg.terminate()
        return 0
    # send
    if not a.text and not a.paths:
        ap.error("send needs FILE_OR_DIR... or --text")
    if a.to:
        host, _, port = a.to.rpartition(":") if a.to.count(":") == 1 else (a.to, "", "")
        host, port = host or a.to, int(port or TCP_PORT)
        locate = lambda: (host, port)
    elif a.peer:
        peer_id = None

        def locate():                    # first by name, afterwards by id (its IP may change)
            nonlocal peer_id
            p = find_peer((lambda p: p["id"] == peer_id) if peer_id else (lambda p: a.peer.lower() in p["name"].lower()),
                          a.myname or me)
            if not p:
                raise LookupError(f"no peer {'with id ' + peer_id if peer_id else 'whose name contains ' + repr(a.peer)} "
                                  "found in 6 s")
            peer_id = p["id"]
            log(f"[send] found {p['name']!r} at {p['ip']}:{p['port']} (id {peer_id})")
            return p["ip"], p["port"]
    else:
        ap.error("send needs --to or --name")
    try:
        res = send_with_retry(locate, collect(a.paths) if a.paths else [], text=a.text,
                              retry=a.retry or not a.fail_after, fail_after=a.fail_after,
                              name=a.myname or me, ident=a.sender_id, streams=a.streams, legacy=a.v1)
    except LookupError as e:
        log(f"[send] FAILED: {e}")
        return 1
    except KeyboardInterrupt:
        log("\n[send] cancelled")
        return 130
    if not res.ok:
        log(f"[send] FAILED: {res.reason}")
    return 0 if res.ok else 1


if __name__ == "__main__":
    sys.exit(main())
