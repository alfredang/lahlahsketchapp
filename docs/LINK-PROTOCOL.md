# LahLah Sketch Link, version 1

One sketch, open on an iPad (or iPhone) and on a Mac or Windows PC at the same time. Either side can draw.
The computer shows a QR code, the iPad scans it, and the two talk **directly** to each other: over Bluetooth, or over
Wi-Fi when both are on the same network. Nothing goes through a server.

Code: `Sketchbook/Features/Link/` (iPad, iPhone, Mac) and `windows/src/link/` (Windows). Change both together.

## Roles and pairing

- **Host**: the computer. Shows the QR code. Runs a WebSocket server on the local network and is the Bluetooth *central*.
- **Guest**: the iPad or iPhone. Scans. Is the WebSocket client and the Bluetooth *peripheral*.

QR text (the host part only matters to a browser; apps read the query):

    https://alfredang.github.io/sketchbook-cast/?link=1&c=<CODE>&k=<KEY>&h=<IP:PORT,IP:PORT>&n=<NAME>

`c` 6 characters from `ABCDEFGHJKMNPQRSTUVWXYZ23456789`; `k` 32 random bytes, base64url without padding; `h` the host's
IPv4 addresses (may be empty); `n` the computer's name, percent-encoded. The key is new for every session and never leaves
the two devices.

The guest tries Wi-Fi (`ws://IP:PORT/link`, every address at once) and starts Bluetooth advertising at the same moment.
Wi-Fi wins if it connects within 2.5 s; otherwise the first to connect wins. Only one transport is used at a time. After a
drop the guest retries both for as long as the session is on. A host accepts one guest; a new connection that proves the key replaces the old.

### Bluetooth

Service `7A1C0001-5B3E-4C0A-9D52-4C61684C6168`. The guest advertises it with the local name `LL-<CODE>`.

| Characteristic | Properties | Direction |
|---|---|---|
| `7A1C0002-5B3E-4C0A-9D52-4C61684C6168` | write, write without response | host to guest |
| `7A1C0003-5B3E-4C0A-9D52-4C61684C6168` | notify | guest to host |

A message is cut into packets: the first is `0x01 | u32be total length | bytes`, the others `0x00 | bytes`. Packets arrive in order.
Messages that arrive while the guest still gives Wi-Fi its head start are kept until it takes the connection. Once linked, the guest
stops advertising and the host stops scanning; both start again after a drop. Only the host can hang up, so a guest that wants to
removes the service and adds it again.
Packet size: the guest uses `central.maximumUpdateValueLength`; the host starts at 180 bytes and, when the guest's `hello`
says `mtu`, uses `min(mtu, 509)`. The connection is up once the host has subscribed to notify.

### Wi-Fi

One message per binary WebSocket frame. Nothing is sent as text.

## Encryption

Every message on either transport is `nonce(12) | AES-256-GCM ciphertext | tag(16)` with key `k`.
Additional data (AAD) is UTF-8: `H` or `G` (the sender: host or guest) followed by the receiver's connection nonce as it
appears in its `hello`. For `hello` itself the AAD is just `H` or `G`.
A message that fails to open closes the connection.

Plaintext: `u32be header length | header (UTF-8 JSON) | body (raw bytes, may be empty)`.
Every header has `t` (type) and `i`, a counter that starts at 1 on each connection and goes up by 1 for each message;
a receiver drops the connection if `i` is not greater than the last one.

## Messages

| `t` | Header fields | Body |
|---|---|---|
| `hello` | `v`: 1, `name`, `os`: `ipados` `ios` `macos` `windows`, `app`: version, `nonce`: 16 random bytes hex, `native`: true where PencilKit runs, `mtu`: guest on Bluetooth only | |
| `want` | (guest or host with no sketch open: share yours) | |
| `file` | `doc`, `cloud`: true when the sender keeps its sketches in iCloud | a whole `.sketch` file, raw deflate. Only between two `native` sides |
| `meta` | see below: everything about the sketch except pixels | |
| `px` | `doc`, `page`, `layer`, `x`, `y`, `w`, `h`, `full` | PNG (sRGB, 1 px = 1 canvas point) that **replaces** that rectangle of the layer. `full`: clear the layer first. `w` = 0: the layer is empty |
| `ink` | `doc`, `page`, `layer` | `PKDrawing` data whose strokes are added on top. Only between two `native` sides |
| `layer` | `doc`, `page`, `layer` | the whole layer as the iPad app's `Layer` JSON, raw deflate. Only between two `native` sides |
| `live` | `doc`, `page`, `layer`, `s` stroke number, `c` `#RRGGBB`, `a` alpha, `w` width, `e` 1 = eraser, `p` new points `x,y,f;x,y,f` (f = width factor 0 to 1), `end` 1 = lifted, `x` 1 = cancelled | |
| `page` | `doc`, `id`: the page now on screen | |
| `ping` `pong` | every 5 s; 15 s of silence ends the connection | |
| `bye` | the user stopped the link | |

`meta`: `{t, doc, title, w, h, dpi, mod: last change in ms since 1970, bg: "#RRGGBB", template: id, page: current page id, pages: [{id, active: layer id,
layers: [{id, name, v: visible, o: opacity, b: blend mode id, clip, alpha, lock, ref, g: group id or null}],
groups: [{id, name, v, o, p: parent group id or null, open}]}]}`. Layers are bottom first. Ids are upper-case UUIDs.
Blend mode ids are the iPad's: `normal multiply darken colorBurn screen lighten colorDodge add overlay softLight hardLight
difference exclusion hue saturation color luminosity`. Template ids are the ones in `library.json`.

## How a session runs

1. Both send `hello`. Anything before the peer's `hello` is refused.
2. The guest, if it has a sketch open, shares it. If not it sends `want`, and the host shares its open sketch, or also answers
   `want`; then whoever opens a sketch first shares it. If both have one open, the guest's is shared.
3. Sharing: between two native sides one `file`. Otherwise `meta`, then for **every** layer a `px` with `full` (current page
   first; `w` = 0 for an empty layer). The receiver saves what it had open, then opens the shared sketch under the same id.
4. While a stroke is drawn: `live`. The receiver shows it as a preview on top of that layer.
5. After any change (stroke, undo, fill, filter, smudge, transform): native sides send `ink` when strokes were only added, else
   `layer`. Otherwise the sender renders the layer (its own pixels with its effects, **without** opacity, blend, visibility or clipping), compares
   with what it last sent or received, and sends the changed rectangle as `px`. Changes to one layer are merged while earlier data is still
   going out. The receiver drops its previews of that layer that have ended.
6. Any change to the structure: `meta` in full. The receiver applies what differs from the structure both had agreed on (by id: added, removed,
   moved, changed fields) and keeps the pixels it has and its own changes. New layers are empty until their `px`. One second after the last
   `meta` from the guest the host sends its own once more: if both changed the same field at once, the host's value stays.
7. Opening another sketch, or turning a page, is followed by the other side (`meta`/`file`, `page`).
8. Both may draw at once. The receiver of `px` compares it with the last state both sides agreed on (what it last sent or received for
   that layer): pixels that differ from it by more than 3 per channel are taken, the others are left as they are now, so a stroke drawn here
   in the meantime survives. `ink` strokes are added to whatever is there.
9. A received change never goes back out, and Undo never takes away the other person's strokes: the receiver makes the same change in every
   saved undo state too (stroke by stroke where it has strokes), and drops states that are left without any difference.
10. A receiver holds changes back while its own user is in the middle of a stroke, and applies them in order right after.
11. When the connection drops, both keep the sketch and go on alone. On reconnecting, step 2 runs again; the receiver merges against the last
   agreed state (rules 6 and 8) and sends back what it drew while apart. A version that can't be merged is kept as a copy.
