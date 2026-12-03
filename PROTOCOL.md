# Ferry wire protocol v1

Ferry moves files (and text/links) between devices on the same local network.
Both the macOS app and the Android app implement exactly this protocol.
`tools/ferry.py` is the reference implementation — when in doubt, it is correct.

All integers are **unsigned big-endian**. All JSON is UTF-8.

## Constants

| Name | Value |
|---|---|
| TCP transfer port (preferred) | `47000` (if busy, bind any free port and advertise that one) |
| UDP discovery port | `47001` |
| Bonjour / NSD service type | `_ferry._tcp` (domain `local.`) |
| Protocol version | `1` |
| Magic | ASCII `FERY` (4 bytes: `46 45 52 59`) |
| Max JSON frame | 1 MiB |
| Recommended I/O buffer | 1 MiB; socket send/recv buffers 4 MiB |

## Device identity

Each install generates a random UUID string once (`id`) and persists it.
`name` is a user-editable display name (default: computer name / phone model).
`platform` is `"mac"`, `"android"` or `"windows"` (`"cli"` for the reference tool). Unknown values must be shown as a generic computer.

## Discovery (devices run BOTH mechanisms; dedupe by `id`)

### A. Bonjour / NSD
Advertise service type `_ferry._tcp` on the TCP transfer port. Service instance name = display name
(the OS may suffix it on conflict). TXT record keys: `id`, `name`, `platform`, `v` (= `"1"`).
Browse for `_ferry._tcp`, resolve to host/IP + port.

### B. UDP beacon
Every 2 s, send this JSON (no length prefix, one datagram) to `255.255.255.255:47001`
**and** to each IPv4 interface's directed broadcast address (e.g. `192.168.1.255:47001`):

```json
{"app":"ferry","v":1,"type":"announce","id":"<uuid>","name":"Farhan's MacBook","platform":"mac","port":47000}
```

Listen on UDP `0.0.0.0:47001` (SO_REUSEADDR / SO_REUSEPORT, SO_BROADCAST).
On receiving an `announce` from another id, record the peer as `(source IP of datagram, port)` and
reply with the same JSON but `"type":"reply"` sent **unicast** to `sourceIP:47001`.
Never reply to a `reply` (prevents loops). Ignore datagrams whose `id` is our own or `app != "ferry"`.

A peer seen only via beacons expires 8 s after its last beacon. Peers seen via Bonjour live until
the browser reports them lost. If a peer is known by both, prefer the most recently confirmed address.
Optionally (Android), also send one `{"type":"bye"}`-style announce is NOT part of v1; just expire.

## Transfer (TCP)

The **sender** connects to the receiver's TCP port. A "frame" is `u32 length` + `length` bytes of JSON.

```
sender → receiver : "FERY" (4 bytes) + u8 version (= 1)
sender → receiver : frame  OFFER
receiver → sender : frame  RESPONSE           (receiver may take up to 120 s — the human is deciding)
if accepted and files non-empty:
  sender → receiver : raw bytes of file[0] (exactly size bytes), then file[1], ... file[n-1]
receiver → sender : frame  DONE                (after every byte is written & flushed to storage)
both close
```

### OFFER
```json
{
  "type": "offer",
  "senderId": "<uuid>",
  "senderName": "Pixel 9",
  "platform": "android",
  "files": [
    {"name": "Photos/IMG_001.jpg", "size": 3145728, "mime": "image/jpeg"},
    {"name": "notes.pdf", "size": 52011, "mime": "application/pdf"}
  ],
  "totalSize": 3197739,
  "text": null
}
```
- `name` may contain `/` to express a folder structure (e.g. a whole folder sent from the Mac).
- `mime` is optional (may be missing or `null`).
- Text/link share: `files` is `[]`, `totalSize` is `0`, `text` is the string. No file bytes follow.
- A zero-byte file is legal (contributes no bytes to the stream).

### RESPONSE
```json
{"type":"response","accepted":true}
{"type":"response","accepted":false,"reason":"declined"}
```
`reason` ∈ `declined`, `busy`, `timeout`, `version`, `error`.
If the magic is wrong or version ≠ 1, the receiver sends `accepted:false, reason:"version"` (when
possible) and closes. If no human decision within 120 s → `timeout`.
Auto-accept: if the receiver has marked `senderId` as trusted ("Always accept from this device"),
it accepts immediately without prompting.

### DONE
```json
{"type":"done","ok":true}
{"type":"done","ok":false,"reason":"<human readable>"}
```

### Cancellation / failure
Either side cancels by closing the socket. The receiver deletes partially written files of the
transfer that failed (files already fully received may be kept). The sender treats EOF/reset before
DONE as failure.

## Receiver storage rules
- macOS: `~/Downloads/Ferry/`. Android: `Download/Ferry/` (MediaStore.Downloads, `RELATIVE_PATH`).
- Sanitize every `name`: split on `/`; drop empty, `.` and `..` components; replace `\`, `:`, NUL and
  control characters with `_`; trim each component to ≤ 200 bytes UTF-8. If nothing is left, use `file`.
  The result must never escape the Ferry folder.
- On name collision, append ` (1)`, ` (2)`, … before the extension: `photo.jpg` → `photo (1).jpg`.
  For a folder share, collision handling applies to the top-level folder only once per transfer
  (all files of that offer go under the same resolved folder).
- Text shares: copy to clipboard and show it; if it is a single http(s) URL, offer to open it.

## Performance requirements
- Never read/write files byte-by-byte; use ≥ 256 KiB (recommended 1 MiB) buffers.
- Stream directly from source to socket and socket to destination file; never load a whole file in memory.
- Progress UI updates are throttled (≤ 10/s); speed is shown in MB/s.
- Target: saturate the Wi-Fi link (typically 20–100 MB/s on 5 GHz). Loopback should exceed 300 MB/s.

---

# v1.1 extensions: resume + parallel streams (backward compatible)

The magic/version byte stays `FERY` + `1`. All new fields are optional; a peer that does not send
them is treated as plain v1 and the sequential v1 flow above is used unchanged.

## Capabilities
- OFFER adds `"caps": ["resume","multistream"]`, `"transferId": "<32 hex>"`, `"chunkSize": 4194304`.
- RESPONSE (accepted) from a v1.1 receiver adds `"caps": ["resume","multistream"]`,
  `"session": "<random token, 32 hex>"`, `"streams": 4` (max parallel data connections it allows, 1–8),
  and `"have": [...]` (see Resume).
- The v1.1 flow is used only if BOTH the offer and the response contain `"multistream"` in `caps`.
  Otherwise the sender streams sequentially exactly as in v1.

## transferId (makes re-sending the same files resumable)
`transferId` = first 32 hex chars of SHA-256 over the UTF-8 string
`senderId + "\n" + for each file in offer order: name + "\t" + size + "\t" + mtimeMillis + "\n"`
(`mtimeMillis` = last-modified time in ms, or `0` if unknown). The same files re-sent later produce
the same id. A text-only offer has no transferId.

## Chunks
Each file is split into chunks of `chunkSize` bytes (last chunk shorter). Chunk count of a file =
`ceil(size / chunkSize)`; a 0-byte file has 0 chunks.

## Resume
The receiver persists partial state per `(senderId, transferId)` for **7 days**: partial file data
(sparse files written with positional writes), the set of completed chunks per file, and the final
names it already resolved. When an OFFER arrives with a known `(senderId, transferId)`:
- RESPONSE `have` lists already-completed chunks: `[{"index": 0, "ranges": [[0,12],[15,16]]}, ...]`
  where ranges are half-open `[start, end)` in chunk numbers. Files with nothing received are omitted.
- If the earlier offer had been accepted by the user (or trusted), the receiver **auto-accepts**
  the resumed offer without prompting, and shows "Resuming…".
- Partial files are NOT deleted on failure/disconnect anymore (only when expired after 7 days, or
  when the user cancels/declines explicitly on the receiver side).
Chunks are recorded as complete only after their bytes are written (and flushed before DONE).

## Data connections (multistream)
After an accepted v1.1 RESPONSE, the control connection stays open and idle. The sender opens
`min(response.streams, 4)` additional TCP connections to the same receiver port. Each sends:
```
"FERY" + u8 1
frame {"type":"join","session":"<token>"}
then repeatedly:  frame {"type":"chunk","index":<file index>,"chunk":<chunk number>,"length":<bytes>} + raw bytes
finally:          frame {"type":"end"}   (then close)
```
- The receiver tells joins apart from offers by the first frame's `type`. Unknown/expired session →
  close the connection.
- The receiver writes each chunk at byte offset `chunk * chunkSize` of file `index`. It must reject
  (close the data connection) a chunk whose index/chunk is out of range or whose length is not the
  exact expected chunk length.
- The sender schedules all missing chunks (file order, then chunk order) through a shared queue that
  the data connections pull from, so small files and big files both go in parallel.
- When every chunk was sent and every data connection ended, the sender sends on the CONTROL
  connection: frame `{"type":"complete"}`. The receiver checks every chunk of every file is present,
  finalizes the files (move into place / clear IS_PENDING), and replies DONE on the control
  connection. If chunks are missing it replies `{"type":"done","ok":false,"reason":"incomplete"}`
  and keeps the partial state (sender may retry → resume).
- If the control connection drops, the receiver aborts the session but KEEPS the partial state.

## Sender auto-reconnect
If a transfer fails because of a network error (not a decline/cancel), the sender automatically
retries: every 3 s for up to 2 minutes, looking the peer up again by `id` in discovery (its IP may
have changed), re-sending the same OFFER (same transferId → receiver answers with `have` and
auto-accepts) and sending only missing chunks. UI shows "Reconnecting…". After giving up, the
transfer is shown as "Paused" with a **Resume** button; re-sending the same files later also resumes.

## Discovery refresh
A "Refresh"/"Scan" action: drop beacon-only peers, immediately send 3 announces 300 ms apart,
restart the Bonjour/NSD browse, and show a "Scanning…" indicator for ~5 s.

## Network-state guidance (all apps)
Ferry only works when both devices share a local network (same Wi-Fi, or one device on the other's
hotspot — internet is NOT needed). Every app detects "no usable local network" (no up, non-loopback
IPv4 interface other than cellular/VPN) and shows a prominent message: "Not connected to Wi-Fi —
connect both devices to the same Wi-Fi, or turn on a hotspot on one device and join it from the
other", with buttons to open the OS Wi-Fi settings (and, on Android, the hotspot/tethering settings).
When devices are on a network but no peer is found for ~10 s, show the hint "Make sure the other
device has Ferry open and is on the same Wi-Fi or hotspot", and show this device's IP(s) for Add-by-IP.
