# iPhone and iPad remote access

PhoneUse for iPhone and iPad (`Mobile/iOS`, Xcode target `phone-use-ios`) is a
remote front end. It shows and controls the devices attached to a Mac running PhoneUse, over
the network or a USB cable. All
device work stays on the Mac: the iPhone or iPad cannot run the daemon, ADB, usbmuxd or
CoreMediaIO. The app depends only on the `PhoneUseRemote` protocol library. Below, “the
iPhone” stands for either; [iPad](#ipad) covers what differs there.

The Android front end (`Mobile/Android`) speaks the same protocol as a network-only client: its
`remote` module re-implements the client side of `PhoneUseRemote` in Kotlin (TLS-PSK through
Bouncy Castle, since Android's TLS stack lacks PSK cipher suites), and `Mobile/Android/interop` checks
it against a server built from `Sources/PhoneUseRemote`. It has no USB path.

| Piece | Layer | Role |
| --- | --- | --- |
| `Sources/PhoneUseRemote` | framework (macOS + iOS) | Transport, messages, pairing, client and server handshake |
| `PhoneUseKit` `ScreenFeedCenter` | framework | One shared screen pipeline per device, used by every client |
| `PhoneUseKit` `RemoteGateway` | framework | Serves authenticated clients from the device hub and screen feeds |
| `Sources/PhoneUseApp/RemoteAccess*` | phone-use | On/off switch, pairing code, paired iPhones, persistence |
| `Mobile/iOS` | phone-use (iOS) | Mac list, pairing, device list, video, touch and controls |
| `Mobile/Android` | phone-use (Android) | The same front end for Android, with a Kotlin port of the client protocol |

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
`host` (the Mac's ID), `pair` (`1` while a pairing code is shown) and `model`.

`model` is the marketing name on Apple silicon (`MacBook Pro (14-inch, 2023)`, read from
IORegistry `product-name`), since identifiers such as `Mac15,3` no longer name the product
line, and `hw.model` (`MacBookPro16,1`) on Intel Macs. The iPhone maps it to a MacBook, iMac,
Mac mini, Mac Studio or Mac Pro icon (`RemoteMacKind`); without it, it guesses from the
computer name and otherwise shows a generic Mac.

- Each paired iPhone has its own key, and its client ID is the PSK identity.
- The listener is rebuilt on the same port whenever the key set changes; established
  connections are unaffected.
- The port is saved, so a paired iPhone can also connect directly to the addresses it
  received at pairing, for example a Tailscale address.
- The port is automatic by default: the system picks one the first time, and it is reused
  while it stays free. If it is busy at launch, the system picks another. In Settings ›
  iPhone and iPad › Port the user can fix a port between 1024 and 65535, for example to allow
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

## USB

An iPhone attached to the Mac by cable connects through usbmuxd, without a shared network or
local network access. The device has to trust the Mac. usbmuxd only lets the Mac open
connections to ports on the device, so the roles of the network transport are kept by splicing:

```
iPhone RemoteClient ─TLS→ 127.0.0.1:ephemeral ⇄ 127.0.0.1:27183 ⇠usbmuxd⇠ Mac relay ⇄ 127.0.0.1:<loopback listener>
```

- **iPhone** (`RemoteUSBListener`): listens on loopback port 27183 (`RemoteUSB.devicePort`),
  never on the network. It restarts the listener when iOS took the socket in the background.
- **Mac** (`RemoteUSBRelay`, owned by `RemoteServer` when it gets a `USBMuxDeviceSource`):
  watches usbmuxd (`Listen`), keeps only `ConnectionType` USB, and for each device tries
  `Connect` to port 27183 every 2 s until the app answers. Devices reached by usbmuxd over
  Wi-Fi are left to the network transport.
- On each open connection the Mac sends `offer{hostID, hostName, hostModel, pairing, protocolVersion, deviceID}`
  (the TXT record's role) and sends it again when the pairing window opens or closes. The
  iPhone lists the Mac and marks it as attached by cable.
- `deviceID` is the usbmuxd serial number of the iPhone the connection reaches, which is the
  UDID the Mac lists the device under (older Macs leave it out). The app cannot read its own
  UDID, so it keeps this one (`RemoteUSBListener.thisDeviceID`, compared without hyphens or
  case) to know itself in any Mac's device list, over the network too. That device is marked
  "This iPhone" and can be shown, but the app sends it no touches, keys, text or pastes: they
  would land on the picture on this very screen and go out again, and a tap meant to bring up
  another device would come back onto a different spot of the screen.
- The Mac's relay splices into a second TLS listener of its own, bound to 127.0.0.1 with the
  same keys and no Bonjour. USB therefore needs neither local network access nor the network
  listener, which macOS takes down when it refuses Bonjour.
- To pair or connect, the iPhone claims the connection with `use`. The Mac connects to its
  loopback listener, records that connection's local port, answers `ready` and splices
  both connections. The iPhone opens a one-connection loopback listener, splices it to the
  claimed connection, and `RemoteClient` connects there with TLS-PSK as over the network. The
  handshake, keys, pairing window and session messages are unchanged. The Mac opens a new offer
  connection at once, for the next session.
- `RemoteServerConnection.overUSB` comes from the recorded local port. Settings shows how many
  attached iPhones run the app and marks connected iPhones with USB.
- The iPhone prefers USB when it has an offer. A cable attempt that fails without the Mac
  answering (timeout, closed connection) falls back to Bonjour and the saved addresses; a
  refusal or a failed TLS handshake does not. A cable session that ends reconnects once by
  itself, which usually continues over the network.

Control messages use the session framing in plain text; everything after `ready` is TLS.

## Framing and handshake

Frames are `[kind u8: 0 JSON / 1 binary][length u32 BE][payload]`, at most 64 MiB. The
handshake works as follows:

1. The server sends `challenge{nonce, hostID, hostName, protocolVersion}`.
2. The client answers `hello{clientID, proof, clientName}`, where
   `proof = HMAC-SHA256(key, nonce ‖ clientID)`.
3. The server replies `welcome{hostName, hostModel, port, addresses}`. The iPhone saves the current
   name, model, port and addresses in place of the ones it got at pairing. After the port changes,
   iPhones on the same network find it through Bonjour. An iPhone that only reaches the Mac
   over a VPN needs one connection on the local network first, or a new pairing by address. Older Macs
   send only `hostName`, and the saved values stay.

Each side sends through a `RemoteOutbox`, so messages arrive in the order they were
queued. Without it, a touch's end could overtake its start.

## Pairing

1. In the Mac's Settings › iPhone and iPad, turn on remote access and choose
   “Pair New iPhone or iPad…”. The Mac shows a 4-digit code.
2. The iPhone lists Macs found over Bonjour or attached by USB. A Mac attached by USB pairs
   over the cable with the same code and key derivation as one found over Bonjour. For a Mac it does not find (another subnet,
   a VPN, a forwarded port), the user chooses “Pair by IP Address…” and types one of the
   addresses the Mac's settings list under Addresses, as `address:port`.
3. The code is valid for 3 minutes and works for one pairing. Ten wrong attempts end the
   window. A wrong code already fails the TLS handshake. While the window is open the Mac
   accepts two pairing PSKs: identity `pair` with HKDF(code, salt: hostID), for a Mac
   found over Bonjour, and identity `pair-direct` with HKDF(code) under its own info
   string, for an entered address, where the iPhone does not know the Mac's ID yet and
   takes it from the `challenge`. Only handshake failures count as attempts; connections
   that hang up before TLS, such as the iPhone's address lookup, do not.
4. Inside that TLS session the iPhone sends `pair{clientID, clientName, X25519 public key, proof}`.
   The Mac adds the client key to its listener, then answers
   `paired{hostID, hostName, hostModel, X25519 public key, port, addresses}`, so the iPhone can
   connect as soon as it has the answer.
5. Both sides derive the long-term client key from the X25519 shared secret, so a code
   seen by someone else does not reveal the key.

Storage:

- **Mac:** `~/Library/Application Support/PhoneUse/Remote/remote-host.json` holds the Mac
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
| `subscribeDevices` | `devices` now and on every discovery or agent change; shut down and hibernated simulators and installed Android emulators that are not running (`avd:<name>`) carry `canStart`, and a device an MCP agent operates carries `occupant` |
| `start{deviceID}` | Boots a `canStart` simulator (`SimulatorLifecycle.start`), resumes a hibernated one (`SimulatorSnapshots.resume`) or launches an AVD (`AndroidEmulators.start`), then answers `started{deviceID, readyID}` once discovery lists `readyID` as ready, or `startFailed{reason}` |
| `open{deviceID}` | Shows one device in place of any shown before: joins its feed with `.capturesFrames`, then answers `opened{width, height, capabilities}`; video is untagged (kind 1) |
| `show{deviceIDs}` | (`multiview`) Shows exactly these distinct devices, any number up to the 255 a one-byte stream can tag: keeps those already shown, opens new ones and closes the rest without a `closed`. Each `opened` carries a `stream`, and that device's video is tagged with it (kind 4). Input goes to the first device until `focus` |
| `focus{deviceID}` | (`multiview`) Input, buttons, screenshots and the clipboard go to this shown device; a finger held on another is lifted |
| `thumbnails{deviceIDs}` | (`thumbnails`) The devices the client draws small, in small windows or previews, replacing the last list; may name devices before `show` opens them. Their encoders send small video, and the others are sized as if only they were shown. An empty list draws every device large |
| `audio{deviceID?}` | (`audio`) Forwards one shown device's sound in place of any other, or stops it with no device; answered with `audio{deviceID, playing, reason?}` |
| `close` | Releases every lease; `closed` for each |
| `touch{phase, x, y}` | Normalized to the upright video; mapped with `previewOrientation.nativePoint` to the session's touch queue |
| `press{button}` | `HardwareButton` raw values listed in `capabilities.buttons` |
| `text`, `key` | US-keyboard text and editing keys share the touch queue; other text goes through `typeText` |
| `paste{text}` | Up to 10,000 characters through `typeText`: one clipboard paste into the focused field, which leaves the text on the device clipboard |
| `readClipboard` | `clipboard{deviceID, text}` with the open device's clipboard text (empty when it holds none), at most 10,000 characters |
| `rotate`, `screenshot`, `keyframe` | Shared-feed rotation; upright PNG (binary kind 2); force a key frame on every shown device |

The Mac also sends `notice` (input failures, stream errors), `closed{reason}` (the
device left, failed, or was taken back) and `error{fatal}`.

`canStart`, `capabilities.clipboard` and `capabilities.audio` decode as false from older
Macs, `occupant` as absent, and `welcome.features` (`multiview`, `audio`, `thumbnails`) as empty. The iPhone sends `start`,
`paste`, `readClipboard`, `show`, `focus`, `audio` and `thumbnails` only when they are offered, so it never
sends a request an older Mac would reject as unknown; with an older Mac it shows one device
with `open`. Two clients starting the same simulator share one boot.

Installed AVDs come from the SDK's `emulator -list-avds` (the SDK is found from
`ANDROID_HOME`, `ANDROID_SDK_ROOT`, the SDK that holds the daemon's adb, or
`~/Library/Android/sdk`). A running emulator's AVD is read with `adb emu avd name`, so it is
listed once, under its adb serial. Starting one runs `emulator -avd <name>` detached (its log
goes to the app's log directory) and waits for `sys.boot_completed`; the emulator keeps running
after the iPhone leaves. The Mac's own device list is unchanged.

The device clipboard is read through the platform's own channel: scrcpy's `GET_CLIPBOARD` on
Android, the CoreDevice pasteboard service over the tunnel on a physical iPhone (the same one
`typeText` stages text on), and `devicectl device pasteboard` or `simctl pbpaste` on a
simulator. Reading never changes it. On the iPhone, “Copy from Device” puts the text on its clipboard and “Paste to Device” sends
the iPhone clipboard as `paste`, so text moves between two devices through the iPhone.

Every device accepts keyboard input, including physical iPhones before iOS 27, as in the Mac preview.

### Agent status

`occupant` mirrors the MCP claim that the Mac's sidebar shows (`MCPDeviceClaims`): the
agent's name, its project folder (`detail`), `since`, `lastActive`, its brand colors and logo
(`brand.mark`, such as `claude`), and `expires`, which is absent while a tool call runs and
set once the claim waits out its idle timeout. Times are on the Mac's clock. `AppDelegate`
passes the claims to `RemoteGateway.setOccupants`, which lists devices again to every
subscribed client when they change, at the start and end of each call. Remote viewers
themselves are not sent: an iPhone sees agents only.

On the iPhone, a device row shows the agent's badge with “In use” or how long ago it acted.
Over a single device's picture, a capsule says “In use by Claude Code” or “Recently used by Claude Code” with the
project and the last action, and its ring breathes while a call runs; the capsule hides
with the controls and passes touches to the device. Side by side, each picture carries the
agent's badge in its lower corner. The logos are `PhoneUseUI`'s `AgentMarks.xcassets`, bundled
into the iPhone app; an unknown agent gets a sparkle on a neutral label.

The iPhone keyboard works like a hardware keyboard attached to the device. The key view
asks for an English, ASCII-capable keyboard: a composing keyboard such as Pinyin never
calls `insertText` on a plain `UIKeyInput` view. Letters reach the device as key presses,
and the device's own input method composes them, so Chinese is typed with the device's
keyboard. Emoji and other characters outside the US layout are pasted with `typeText`.

## Video

Each client has its own `H264FrameEncoder`, running off the main actor in a two-stage
encode/send pipeline. Streams notify the gateway directly whenever a new frame arrives,
and encoding runs only when the frame or `feed.frameRotation` changed: a simulator stream
wraps its live IOSurface directly as a zero-copy `CVPixelBuffer` (or GPU-rotates it via
Core Image when turned) and reuses it until the next damage report, so a still screen
sends nothing. Encoding frame N+1 overlaps with transmitting frame N across a 1-slot
handoff so stale frames are skipped before encoding rather than queued on the wire, and
the encoder dynamically scales its bitrate based on measured send latency.

Binary kind 1 is `[flags][w][h][timestamp][parameter sets][AVCC NAL units]`. Key frames
carry SPS/PPS. Kind 4 is the same packet with the `opened` stream after the kind byte, for
devices shown with `show`. Each shown device has its own encoder; with several, they are
sized for their share of the iPhone (1280 px for two, 1024 px for three or four, 768 px up to
nine, 640 px beyond) and split the bitrate; from five devices each sends at most 30 frames a
second. Devices named in `thumbnails` get a small encoder instead (720 px, 30 frames a second,
at most 1 Mbps, 1.5 Mbps over USB), and the share of the others counts only the large ones, so
one large device among small windows or previews is encoded as if alone. Changing how many are
shown, or which are small, restarts the affected encoders with a key frame. On the iPhone, `RemoteSession` routes video packets directly from its
socket reader to `VideoSurfaceView`'s dedicated `.userInteractive` decode queue, bypassing
the main actor and feeding `AVSampleBufferDisplayLayer` with display-immediately samples.
Transient bursts wait briefly for the hardware decoder instead of dropping immediately;
after a real stall, background flush or decode failure it flushes and asks for a key frame
(debounced to prevent keyframe storms). Consecutive pending touch-move messages coalesce
in `RemoteOutbox` so dragging stays responsive.

### Several devices at once

With `multiview`, any number of devices can be shown, like a video call's speaker view,
gallery and minimized call (`MacConnection.Layout`):

- **Small windows** (`windows`). “⌄” in the header, or “Minimize” in the floating ball's menu,
  shrinks the devices into small windows over the device list, which stays usable to open
  or start more; a device opened or started meanwhile joins the windows. The windows stack
  like windows on a desk (`FloatingWindowsLayer`): the one on top plays live, up to two
  more show their edges, and a count opens a switcher listing all of them by name, to bring
  one to the top, bring it up, put it on the stage or close it. The whole stack is dragged
  to either side, or pushed past it into a tab. One stack per connection
  (`FloatingDeckState`) keeps its order and place between the list and the device screen.
- **One device large** (`focused`). Tapping a small window, or a device in the list, brings
  it up alone; the others stay in the stack over its picture, and the device it replaced
  goes on top of the stack to tap back to.
- **The stage** (`stage`), in two styles remembered for the next stage (`StageStyle`).
  “Main Screen” puts the focused device large with the others in a strip of live previews, below on
  an upright iPhone, beside on a turned one, and on iPad wherever it leaves the large device
  clearly larger; tapping a preview swaps it with the large device, which takes the
  preview's place. Only the large device takes input. “Equal Size” draws every device the same
  size: `RemoteGrid` picks the columns and rows that make the pictures largest, every cell
  shaped like the tallest picture, with a short last row centered. When every device at once
  would leave cells narrower than 64 points, `RemoteGrid.pageCapacity` splits them into
  pages turned with buttons, so a swipe on a picture still reaches its device. A bar of
  device chips shows which one receives input; touching a device's picture focuses it, and
  its outline turns mint.

The header's layout menu, the floating ball's “Layout”, the list's “Stage” and the iPad
Device menu switch between them. “+” in the header, the rail or the floating ball's menu
opens “Add Devices”, which adds one ready device or all of them, or starts a simulator that
joins the current layout once ready. The list's “Select” picks devices to open on the stage,
and a row's menu adds one to the small windows. The controls, keyboard, clipboard, sound
and screenshots act on the focused device.

Each device has one picture at a time: its own `VideoSurfaceView`, which `MacConnection`'s
media router hands every tagged packet. While the device screen leaves for the small
windows, it draws no pictures, so the windows over the list take the devices' video. Views
that appear together ask for one key frame between them. `MacConnection` tells the Mac
which devices are drawn small (`thumbnails`): those in small windows and previews, none on
the equal stage or while recording. New devices are announced small before `show` opens
them, and a large device that leaves is closed before the next one is drawn large. Picture
in Picture follows one layer, so it is offered only while one device is shown. A device
window of its own has no list to return to: closing its large device brings up the next.

### Sound

Android 11 and later forward their sound (`capabilities.audio`). The daemon runs a second,
audio-only scrcpy server per device (`startAndroidAudio`, `audio_codec=aac`,
`audio_source=output`, which silences the device's own speaker while captured) behind the
same token relay as video; Swift reads its AAC packets (`AndroidAudioRelay`). One capture per
device is shared by every listening client (`RemoteAudioFeeds`) and stops with the last one.
Binary kind 3 is `[stream][flags: 1 = AudioSpecificConfig][timestamp][AAC frame]`; timestamps
follow the device's own timing on the Mac's video clock, re-anchored when they drift.

On the iPhone, “Sound” plays the focused device: `DeviceAudioPlayer` decodes with
`AVAudioConverter` and plays through `AVAudioEngine`, keeping at most about 170 ms queued and
dropping what piles up behind a slow link. Picture in Picture and sound share one mixable
`.playback` session (`PlaybackAudioSession`), active while either holds it. Simulators and
physical iPhones do not forward sound.

### Picture in Picture

`PictureInPicture` (`Mobile/iOS`) wraps `AVPictureInPictureController` around
the same `AVSampleBufferDisplayLayer`, so the floating window shows the stream without a
second decoder. The app declares the `audio` background mode and uses a mixable `.playback`
audio session while a screen is open; the stream is silent and other audio keeps playing.

- The PiP button appears once the first frame is shown, and PiP starts automatically when
  the app leaves the foreground with a picture on screen. While the window floats, the
  in-app screen shows a placeholder and takes no touches.
- The content is live: no timeline, and the skip buttons do nothing. Pause freezes the
  decoder on the current picture; resuming asks for a key frame.
- Returning to PhoneUse ends PiP, because touch control needs the inline picture.
- When the screen closes or the connection fails, PiP ends. SwiftUI holds view updates in
  the background, so this watches `MacConnection`'s publishers. AVKit ignores
  `stopPictureInPicture()` in the background and clearing the content source keeps the
  layer in the closed window, so the view builds a new `VideoSurfaceView` when the app returns.
- iPhone simulators report PiP as unsupported and hide the button; iPad simulators and
  devices support it.

### Recording

With one device, “Record Screen” writes the received H.264 access units into an MP4 with `AVAssetWriter` in
passthrough, without decoding or re-encoding (`ScreenRecorder`, fed by `MacConnection`'s
video router before the decoder, so a paused PiP window keeps recording). Recording starts
at the next key frame and asks the Mac for one. Sample times come from the Mac's frame
timestamps; a still screen adds no frames, and the movie ends when recording stops so the
last picture keeps its length. A frame the writer cannot take waits for a new key frame.
Because a passthrough track keeps one format, a rotation or size change ends the recording
and keeps what was recorded. The movie goes to Photos (add-only access); closing the screen
or losing the device stops and saves it.

With several devices, “Record All Devices Together” records them in one movie (`CompositeRecorder`): each
stream is decoded with VideoToolbox, the latest picture of each is drawn into the `RemoteGrid`
that makes them largest within 1920 px on the long side (cells shaped like the tallest picture), and
the result is encoded at up to 30 frames a second, skipping frames while nothing changes.
Rotation is redrawn rather than ending the recording; a device that closes keeps its last
picture; changing which devices are shown ends the recording.

Sound playing when a recording starts is copied into it as AAC without re-encoding; sound
turned on later is not recorded.

## iPad

The same app runs on iPad, built around what iPad users reach for: a sidebar, windows,
a keyboard and a pointer. In Slide Over or a narrow Split View the iPhone layout applies.

- **Sidebar.** `HostListView` is a `NavigationSplitView`: Macs in the sidebar, the selected
  Mac's devices beside them. Each window opens on the Mac it showed last (`SceneStorage`).
  On iPhone and in narrow windows it collapses into the familiar list that opens a Mac.
- **Windows.** The app supports multiple scenes. “Open in New Window” in a device's context menu,
  in selection mode, or in a screen's “More” menu opens the devices in a `DeviceWindow`
  (`WindowGroup(for: DeviceWindowValue)`) for Split View and Stage Manager. Each window
  keeps its own session with the Mac, which serves several from one paired client; the
  window is titled with its devices, restores them after relaunch, and closes when its last
  device closes. The idle timer stays off while any window shows a device.
- **Controls.** The screen starts with its buttons in sight rather than behind the
  floating ball (full screen is still a tap away). The header stays on top, and the buttons,
  with titles, sit beside the pictures or below them, whichever takes less from the
  pictures: beside a phone's tall picture in either orientation, below a tablet's.
- **Hardware keyboard.** While one is attached (`GCKeyboard`), the focused device's view
  takes its keys without the on-screen keyboard: text, Return, Tab, Backspace, Escape and
  arrow keys, which repeat while held. ⌘V pastes the iPad clipboard into the device.
  Shortcuts with ⌘, ⌃ or ⌥ go to the app's menus.
- **Device menu.** `DeviceCommands` adds a “Device” menu, in the iPadOS menu bar and the
  shortcut list shown while ⌘ is held, acting on the window in front (`focusedSceneValue`).
  Shortcuts follow Simulator's: Home ⇧⌘H, Recents ⌃⇧⌘H, Lock ⌘L, Back ⌘[, rotation ⌘← ⌘→,
  Screenshot ⌘S, Record ⌘R, Keyboard ⌘K, Paste to Device ⇧⌘V, Copy from Device ⇧⌘C, Full Screen ⇧⌘F, and ⌘1–⌘9 to
  control one of several devices. The layouts are listed by name; ⌘0 enters or leaves the
  stage, ⇧⌘0 switches its style and ⇧⌘N adds devices. While the devices float in small
  windows over the list, the menu brings one up or puts them on the stage.
- **Pointer.** Clicks are pointer touches (`UIApplicationSupportsIndirectInputEvents`).
  Two-finger trackpad scrolling and the mouse wheel drag the device's screen like a finger,
  so lists scroll as they would on the device; a secondary click goes back on devices with
  a back button, as in scrcpy. Buttons and device chips highlight under the pointer.
- **Drag and drop.** Text dropped on a device's picture, for example from Safari in Split
  View, is pasted into its focused field.
- Messages name the iPad rather than the iPhone, and the Mac lists iPads with their own icon.

## Mac app behavior

- Remote access is off by default.
- When macOS refuses the app local network access, Bonjour fails with NoAuth right after the
  listener is ready. The listener comes back on its port without Bonjour (USB, VPN and entered
  addresses keep working), and Settings asks for access with “Open Local Network Settings” and “Retry”.
  Opening a pairing window also tries Bonjour again. Every ad-hoc rebuild is a new app to macOS
  and asks again.
- While it is on, closing the last window does not quit the app and the MCP idle quit is
  suspended, so the iPhone can still reach the Mac. ⌘Q quits.
- A device that an iPhone shows appears as occupied in the sidebar. An agent's claim wins
  when both use the same device. “Clear Activity Notice” closes the device for the iPhone.
- While a paired iPhone is connected, the bottom of the main window's sidebar shows it: its
  name, the devices it shows and whether it came over USB, or the count when several are
  connected. Clicking the row lists each iPhone and iPad and links to Settings › iPhone and iPad. The
  framework provides the slot (`deviceSidebarFooter`), and the app fills it (`RemoteClientsStatus`).
- Settings reopens on the tab used last.

## Building

```sh
xcodegen generate
xcodebuild -project phone-use.xcodeproj -scheme phone-use-ios \
  -destination 'generic/platform=iOS Simulator' build
```

To install on an iPhone or iPad, open the project in Xcode, choose your team for `phone-use-ios`,
and run.

## Limitations

- The iPhone keyboard has no IME of its own (see above). Composing happens on the device,
  which needs a Chinese keyboard enabled there.
- An entered address can only be changed by pairing again by address. The Mac lists its
  own interface addresses; a public address behind a router has to be known by the user.
- One finger is tracked; multi-touch gestures are not sent.
- Picture in Picture shows only a single device. Each additional device shown at once costs
  the Mac an encoder and the iPhone a decoder, so many devices get small, 30-frame pictures.
- Sound comes from Android 11 and later only; iOS simulators and physical iPhones are silent.
  Captured sound plays on the iPhone instead of the device.
- USB needs the PhoneUse app open on the iPhone, or showing Picture in Picture; otherwise iOS suspends it in the background. Another app
  on the iPhone could listen on or connect to the same loopback port. It cannot pass the TLS-PSK
  handshake, but it can make a Mac appear in the list.
