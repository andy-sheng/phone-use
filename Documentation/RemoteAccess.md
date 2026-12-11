# iPhone remote access

PhoneUse for iPhone (`Sources/PhoneUseMobile`, Xcode target `phone-use-ios`) is a remote
front end. It shows and controls the devices attached to a Mac running PhoneUse. All
device work stays on the Mac: the iPhone cannot run the daemon, ADB, usbmuxd or
CoreMediaIO. The iPhone app depends only on the `PhoneUseRemote` protocol library.

| Piece | Layer | Role |
| --- | --- | --- |
| `Sources/PhoneUseRemote` | framework (macOS + iOS) | Transport, messages, pairing, client and server handshake |
| `PhoneUseKit` `ScreenFeedCenter` | framework | One shared screen pipeline per device, used by every client |
| `PhoneUseKit` `RemoteGateway` | framework | Serves authenticated clients from the device hub and screen feeds |
| `Sources/PhoneUseApp/RemoteAccess*` | phone-use | On/off switch, pairing code, paired iPhones, persistence |
| `Sources/PhoneUseMobile` | phone-use (iOS) | Mac list, pairing, device list, video, touch and controls |

## Shared screen feeds

Android allows one video stream per device (a second `startAndroidVideo` evicts the
first), and preparing a physical iOS device closes its session. Clients therefore never
create streams themselves. `ScreenFeedCenter.shared` keeps one `ScreenFeed` per device.
The Mac preview (`ScreenModel`) and each remote client hold a `ScreenFeedLease`:

- The first `connect()` runs the pipeline: prepare, open with retries (a refused Wi-Fi
  pairing is not retried), probe the preview rotation, then start the stream. Later
  leases join the running feed.
- The feed's maintenance loop follows orientation and display changes, replaces a Mirror
  stream when the display changes, and upgrades screenshot polling to video once video
  is available. Events go to every lease.
- `changeGeometry` runs one rotation or fold at a time. Before it starts, it awaits each
  lease's `willChangeGeometry` hook; the Mac preview finishes its recording there. On
  Android it then replaces the stream for the new size.
- Releasing the last lease stops the stream and restores the preview rotation. A new
  `connect()` waits for that restore to finish before preparing again.
- `terminate(deviceID:)` ends the feed for everyone before the device's session closes,
  for example before a simulator is erased. `prepareSessionIfIdle` skips preparation while
  a feed uses the device.
- `.capturesFrames` turns on frame copies for the current stream and every stream that
  replaces it. The gateway needs these copies to encode video.

## Transport

The Mac listens on TCP with TLS 1.2 PSK (`TLS_PSK_WITH_AES_128_GCM_SHA256`), using
Network.framework, and advertises Bonjour `_phoneuse._tcp`. The TXT record carries
`host` (the Mac's ID) and `pair` (`1` while a pairing code is shown).

- Each paired iPhone has its own key, and its client ID is the PSK identity.
- The listener is rebuilt on the same port whenever the key set changes; established
  connections are unaffected.
- The port is saved, so a paired iPhone can also connect directly to the addresses it
  received at pairing, for example a Tailscale address.
- The port is automatic by default: the system picks one the first time, and it is reused
  while it stays free. If it is busy at launch, the system picks another. In Settings ›
  iPhone 远程 › 端口 the user can fix a port between 1024 and 65535, for example to allow
  it through a firewall or router. A fixed port is never swapped silently. If it is busy,
  starting fails with an error in Settings. Changing the port starts the new listener
  before the old one closes, so a busy port changes nothing and open sessions continue.
  Clearing the field goes back to automatic and keeps the current port.
- The iPhone tries the Bonjour service, the address the user entered (if any) and the
  saved addresses at once and keeps the first that completes TLS. An entered address
  without a port, or with the Mac's own port, follows the Mac's current port; another
  port (a router forwarding it) is kept as entered. It first resolves the Bonjour service to one address over
  plain TCP: on a service endpoint, Network.framework retries a failed TLS handshake
  instead of reporting it, so a wrong key would otherwise look like a timeout. A failed
  handshake on any address ends the attempt, since every address leads to the same Mac.
- A long-running `NWBrowser` can miss a Mac that registers its service again after
  PhoneUse restarts. The iPhone browses again when it returns to the foreground, and
  before connecting to a paired Mac it does not currently see.

Frames are `[kind u8: 0 JSON / 1 binary][length u32 BE][payload]`, at most 64 MiB. The
handshake works as follows:

1. The server sends `challenge{nonce, hostID, hostName, protocolVersion}`.
2. The client answers `hello{clientID, proof, clientName}`, where
   `proof = HMAC-SHA256(key, nonce ‖ clientID)`.
3. The server replies `welcome{hostName, port, addresses}`. The iPhone saves the current
   name, port and addresses in place of the ones it got at pairing. After the port changes,
   iPhones on the same network find it through Bonjour. An iPhone that only reaches the Mac
   over a VPN needs one connection on the local network first, or a new pairing by address. Older Macs
   send only `hostName`, and the saved values stay.

Each side sends through a `RemoteOutbox`, so messages arrive in the order they were
queued. Without it, a touch's end could overtake its start.

## Pairing

1. In the Mac's Settings › iPhone 远程, turn on remote access and choose
   “配对新的 iPhone…”. The Mac shows a 4-digit code.
2. The iPhone lists Macs found over Bonjour. For a Mac it does not find (another subnet,
   a VPN, a forwarded port), the user chooses “输入 IP 地址配对…” and types one of the
   addresses the Mac's settings list under 连接地址, as `address:port`.
3. The code is valid for 3 minutes and works for one pairing. Ten wrong attempts end the
   window. A wrong code already fails the TLS handshake. While the window is open the Mac
   accepts two pairing PSKs: identity `pair` with HKDF(code, salt: hostID), for a Mac
   found over Bonjour, and identity `pair-direct` with HKDF(code) under its own info
   string, for an entered address, where the iPhone does not know the Mac's ID yet and
   takes it from the `challenge`. Only handshake failures count as attempts; connections
   that hang up before TLS, such as the iPhone's address lookup, do not.
4. Inside that TLS session the iPhone sends `pair{clientID, clientName, X25519 public key, proof}`.
   The Mac adds the client key to its listener, then answers
   `paired{hostID, hostName, X25519 public key, port, addresses}`, so the iPhone can
   connect as soon as it has the answer.
5. Both sides derive the long-term client key from the X25519 shared secret, so a code
   seen by someone else does not reveal the key.

Storage:

- **Mac:** `~/Library/Application Support/DeviceHub/Remote/remote-host.json` holds the Mac
  ID, the last port and the port the user fixed, if any. `remote-clients.json` holds paired iPhones and their keys. The directory is
  0700 and the files are 0600. Files are used instead of the Keychain so that rebuilt,
  unsigned copies can read them without a prompt.
- **iPhone:** host details, including an entered address, are in a file and each host's key is in the Keychain
  (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, not synced).

Removing an iPhone on the Mac disconnects it at once and drops its key. Its next
connection fails the TLS handshake, and the iPhone asks to remove the Mac and pair again.

## Session messages

| Client → Mac | Effect |
| --- | --- |
| `subscribeDevices` | `devices` now and on every discovery change (hibernated simulators are left out) |
| `open{deviceID}` | Joins the device's feed with `.capturesFrames`, then answers `opened{width, height, capabilities}` |
| `close` | Releases the lease; `closed` |
| `touch{phase, x, y}` | Normalized to the upright video; mapped with `previewOrientation.nativePoint` to the session's touch queue |
| `press{button}` | `HardwareButton` raw values listed in `capabilities.buttons` |
| `text`, `key` | US-keyboard text and editing keys share the touch queue; other text goes through `typeText` |
| `rotate`, `screenshot`, `keyframe` | Shared-feed rotation; upright PNG (binary kind 2); force a key frame |

The Mac also sends `notice` (input failures, stream errors), `closed{reason}` (the
device left, failed, or was taken back) and `error{fatal}`.

Every device accepts keyboard input, including physical iPhones before iOS 27, as in the Mac preview.

The iPhone keyboard works like a hardware keyboard attached to the device. The key view
asks for an English, ASCII-capable keyboard: a composing keyboard such as Pinyin never
calls `insertText` on a plain `UIKeyInput` view. Letters reach the device as key presses,
and the device's own input method composes them, so Chinese is typed with the device's
keyboard. Emoji and other characters outside the US layout are pasted with `typeText`.

## Video

Each client has its own `H264FrameEncoder`. The gateway polls the feed's newest frame at
most 60 times a second and encodes it only when it changed: a new pixel buffer or image,
or a new rotation. A simulator stream copies its framebuffer into a new image only after
the simulator reports damage, and returns the same image until then, so a still screen
sends nothing. Frames are turned upright with `feed.frameRotation`. Only one frame is in
flight at a time, so a slow link drops frames instead of queueing them.

Binary kind 1 is `[flags][w][h][timestamp][parameter sets][AVCC NAL units]`. Key frames
carry SPS/PPS. The iPhone builds a `CMVideoFormatDescription` from them and feeds an
`AVSampleBufferDisplayLayer` with display-immediately samples. After a decode failure it
asks for a key frame. When the renderer falls behind, it drops delta frames, asks for a
key frame and flushes its queue before showing it, so the picture never lags behind a
backlog.

## Mac app behavior

- Remote access is off by default.
- While it is on, closing the last window does not quit the app and the MCP idle quit is
  suspended, so the iPhone can still reach the Mac. ⌘Q quits.
- A device that an iPhone shows appears as occupied in the sidebar. An agent's claim wins
  when both use the same device. “清除使用提示” closes the device for the iPhone.

## Building

```sh
xcodegen generate
xcodebuild -project phone-use.xcodeproj -scheme phone-use-ios \
  -destination 'generic/platform=iOS Simulator' build
```

To install on an iPhone, open the project in Xcode, choose your team for `phone-use-ios`,
and run.

## Limitations

- The iPhone keyboard has no IME of its own (see above). Composing happens on the device,
  which needs a Chinese keyboard enabled there.
- An entered address can only be changed by pairing again by address. The Mac lists its
  own interface addresses; a public address behind a router has to be known by the user.
- One finger is tracked; multi-touch gestures are not sent.
