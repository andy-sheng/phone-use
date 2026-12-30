# Device platform boundaries

The PhoneUse app, CLI and MCP server use
`DeviceSession` from PhoneUseKit. The app runs its own daemon, chosen by `PhoneUseConfiguration`. Platform selection
occurs when the session opens; each session owns one `DeviceConnection` implementation.

| Layer | Shared contract | iOS implementation | Android implementation |
| --- | --- | --- | --- |
| Control | `DeviceConnection` | `Platforms/iOS/IOSDeviceConnection.swift`: RemoteXPC services and HID | `Platforms/Android/AndroidDeviceConnection.swift`: Android daemon RPC |
| Preview | `ScreenStream` | `ScreenStreams/iOS`: HEVC Mirror and CoreMediaIO USB capture | `ScreenStreams/Android`: scrcpy framing, H.264 decoding and video lifetime |
| Fallback | Screenshot surface | Provider reports a USB video failure and permits video retries | Provider reports the video failure and offers an explicit reconnect |
| Daemon worker | Supervisor routing and worker lifecycle | Apple device worker | scrcpy control-only input channel plus a separate scrcpy video manager |

`DeviceSession` does not construct Apple HID or service messages. The Android adapter
never calls Apple services. The screen model does not choose a codec or operate ADB,
CoreMediaIO or a video socket. Providers own platform-specific preparation and recovery
policy. In particular, selecting Android does not trigger Apple USB re-enumeration.

## Preview connections

Selecting or discovering a device shows an idle device frame with a central
Connect button. `ScreenModel` requires an explicit request for that device before
calling the platform's preparation provider or opening a `DeviceSession`.
Changing selection clears the request, including when switching back to a
previous device. A transient readiness/link change on the same device retains
an existing request so USB screen-capture re-enumeration can finish normally.

The connection placeholder shows progress and Cancel while opening, and Retry
after a failed attempt. Each view task has a generation so a late result from a
cancelled or replaced attempt cannot overwrite the new selection's state.
Preview cancellation releases the preview's hold on the stream without closing shared
daemon workers used by automation, CLI or MCP. Their explicit session-opening behavior
stays independent of the preview's Connect button.

Screen streams belong to the backend, not to a view. `ScreenFeedCenter.shared` in
PhoneUseKit keeps one `ScreenFeed` per device: preparation, opening with retries, the
stream, preview rotation, maintenance and geometry changes. The Mac preview and each
iPhone remote client hold a `ScreenFeedLease` and receive the same events, so they can
show the same device at once. Android allows only one video stream per device, and
preparing a physical iOS device closes its session, so nothing else may create a second
stream for a device in use. The stream stops, and the preview rotation is restored,
when the last lease is released. Closing a device's session goes through
`terminate(deviceID:)` first. See [iPhone remote access](RemoteAccess.md).

USB video depends on macOS's `iOSScreenCaptureAssistant`, which can hang and then fails every
start until it is restarted. `AVCaptureSession` hides this: `startRunning()` blocks for about 25
seconds, `isRunning` stays true, and the session posts that it started right after its runtime
error. `CaptureSessionStarter` takes whichever notification comes first and gives up after 10
seconds. The provider then uses screenshots, says why in the preview, and records
`preview.video.start.failed`. The feed tries USB video again 5 seconds later, backing off to a
minute, and starts no further capture while macOS still holds the last one. A connected iPhone
whose display is off sends no frames either, so missing frames alone are not a failed start.

`PhoneUseUITests` exercises selection without transport side effects, explicit
retry, cancellation and late completion; it is included in `swift test`.

## Recording and physical iOS lock

Physical devices advertising `com.apple.coredevice.feature.screenrecording` use native
`devicectl device capture screen-record` first. Devices without that capability use the
preview's existing USB sample buffers or Mirror HEVC stream, written as a video-only MP4
on the Mac. Android remuxes the scrcpy H.264 samples the same way; a headless (MCP)
recording holds a `ScreenFeedLease` and records the shared feed's stream rather than opening
a second one, and it ends, keeping its prefix, when the feed replaces that stream. Compressed
streams keep the samples since their last keyframe (scrcpy sends one every 10 seconds) in
`RecordingPreroll`, at most 1200 samples or 32 MiB; a recording writes them before its AVAssetWriter
session start, so they decode the first frame and the edit list leaves them out, and the movie
opens on the screen shown when recording began. One stream can feed several recordings at once. Appearance support or an OS version alone does not establish recording support. Simulator
recording always uses `simctl io recordVideo`, independently of its settings backend.
Screenshot-only connections do not offer recording. Stopping or switching the preview
finalizes the current movie; stream errors, dropped compressed frames or format changes
stop recording and report the failure, preserving any playable prefix.

Physical iOS lock uses a 100 ms Consumer/Power press (page `0x0C`, usage `0x30`),
verified on iPhone 16 / iOS 26.5. The old 500 ms hold invoked Siri instead of locking.
Presses release their key even when the hold is cancelled.

The `screenshot` button takes the device's own screenshot, unlike the screenshot command, which
reads the screen from the Mac and which apps cannot notice. iOS holds Lock and Volume Up together
for 100 ms, verified on iPhone 16 / iOS 26.5 and on iOS 18.3 and 27.0 simulators; Android sends
`KEYCODE_SYSRQ`, verified on an Android 17 emulator. Models with a Home button use Lock and Home.
An iPhone SE simulator (iOS 18.3) handled those as two separate presses and locked the screen in
every order and timing tried, so both the button and that combination are refused there before any input.

Buttons can be held together (`phone-use press lock+volume_up [ms]`, `buttons` over MCP). They go
down in the given order and come up in reverse, and a failed or cancelled hold releases them all.
iOS holds them for 100 ms by default, Android for 600 ms because its screenshot combination needs
500 ms up to Android 11. On iOS, Lock with a volume button brings up the power off slider about a
second in (iOS 18.3 and 27.0 simulators, 2.5 s hold). A real iPhone goes on to the Emergency SOS
countdown and call, so holds over 3 s are refused before any input. On an Android 17 emulator Lock
with Volume Down takes a screenshot and Lock with Volume Up opens the power menu; neither changes
the volume or turns the screen off.

The Action button is Telephony page usage `0x0B/0x2D` and Camera Control is `0x90/0x21`.
SpringBoard runs the Action button's function only after 0.4 s and shows its current setting for a
shorter press, so it is held for 600 ms by default. Both were verified on iPhone 16 / iOS 26.5: two
Action presses switched silent mode and back, and Camera Control opened the camera on its second
press, after a prompt that a phone lying still shows first. Taking a picture with it was not tried. The Action button also works on an iOS
27.0 simulator; Camera Control does nothing on simulators, so they do not offer it.

`DeviceSummary.buttons` is the one list of what a model has. `list_devices`, the Mac control bar and
device frame, the web preview and the remote apps all read it, and `DeviceSession` refuses any other
button before input. It goes by the iPhone's model number and takes a model newer than the ones known
to have both buttons.

Physical iOS touches are raw universal HID touchscreen reports, except a touch that starts
within 1.5% of a screen edge (in native portrait coordinates). That whole gesture goes to the
Indigo digitizer (`com.apple.coredevice.feature.remote.hid.digitizer`, `IndigoDigitizerEvent`)
with its starting edge: none 0, top 1, left 2, bottom 3, right 4. SpringBoard ignores edge
swipes that carry no edge, so raw reports never reach Home or Notification Center. Bottom,
top and left were verified on iPhone 16 / iOS 26.5; right follows the enum order. The native
preview also accepts drags that start on the bezel, which begin exactly on the nearest edge.

A gesture of several fingers (`TouchPaths`) always uses the touchscreen reports, which have five
contact slots. Every report names every finger, and the one that lifts them repeats their
identities without the touch bits. It therefore carries no edge. A simulator's digitizer event
has only `pointOne` and `pointTwo`, so simulators take two fingers.

Touches and buttons get no reply, so a dead channel does not show by itself. The device can drop
its idle connections while the Mac sleeps, and the daemon's relay then keeps accepting input for
about two minutes before it closes. A service channel that has been silent for five seconds must
therefore answer an HTTP/2 ping before it is used again. One that does not answer within two
seconds is recorded as `xpc.ping.timeout` and `ios.channel.stale`, then reopened before the input
is sent.

## iOS nearby pairing

`wireless_pairing.py` owns explicit, three-minute discovery and pairing sessions.
It browses `_remotepairing-manual-pairing._tcp` without requiring an existing pair
record, and advertises `_remotepairing-pairable-host._tcp` for iOS/iPadOS 27's
device-initiated flow in Settings > Developer > Paired Macs. The host listens on
one dual-stack port. The app displays the setup code through a callback; the
daemon never prompts on stdin or prints the code to stdout or logs.

The local RPC methods are `startWirelessPairing`, `wirelessPairingStatus`,
`pairNearbyDevice` and `stopWirelessPairing`. Status and actions require both the
session ID and its owning socket connection. A stale stop request cannot close
a replacement session. Closing the sheet, losing its RPC connection, expiry or
daemon shutdown cancels discovery and handshakes, closes peer sockets, and
withdraws the advertisement. Only a successful authenticated pairing persists
a pair record and joins the normal shared device list; browsing alone never
makes an unknown device ready. Xcode's pairing keys are not imported.

Normal Wi-Fi discovery combines system `usbmuxd` devices with connection type
`Network` and `_remotepairing._tcp` advertisements matching the library's pair
records. System connections work even when this tool has never created a remote
pair record: their name, OS version and readiness come from trusted network
lockdown, and the worker opens `CoreDeviceProxy` over that same network link.
The system trust stays in the system; this path neither imports Xcode keys nor
performs a new pairing. USB keeps priority when both links are present.

Bonjour browsing (RemotePairing discovery, connection and nearby pairing) goes
through the system mDNSResponder (`dns_sd`), not pymobiledevice3's own UDP 5353
sockets: when a VPN or TUN proxy owns the multicast route, raw queries leave
through the tunnel and no device answers. Sleeping iPhones drop out of both
Bonjour and the `usbmuxd` list while staying reachable, so the daemon keeps
`usbmuxd` sightings for 90 s and RemotePairing sightings for 30 s, renews a quiet
RemotePairing peer with a plain TCP connect to its last advertised address, and
hands those addresses to the worker to try before a fresh browse. A device with
an open Wi-Fi session stays attached while its worker's tunnel is alive.
A first connection without USB obtains its actual OS version from the worker
before selecting mirror video and the iOS 27 HID authentication policy.

A RemotePairing record can exist and still be refused. The device forgets this
Mac when its trusted computers are cleared, and pymobiledevice3 derives the host
identifier from the hostname unless the record stores one. Each USB attachment
therefore runs pair-verify over `com.apple.dt.remotepairingdeviced.lockdown` and
pairs again, without a prompt, only when the device refuses the record; the new
record pins `host_identifier`. Over Wi-Fi, a pair-verify answer with the
authentication TLV error (`0x02`) is a refusal rather than a lost connection: the
worker stops trying other addresses, writes `devicehubRejectedAt` into the shared
record and fails with `wirelessPairingRejected`. Other TLV errors and transport
failures keep the previous retry behaviour. The network device then reports
`wirelessPairingExpired` instead of `ready`, so neither app reconnects in a loop.
The next USB attachment discards a marked record before pairing, since lockdown
may still verify a record Wi-Fi refused; a new pairing from either app rewrites
the record without the marker. Logs name `wireless.verify.rejected`,
`wireless.repaired` (with `reason=missing|refused|rejectedOverWifi`) and
`wireless.repair.failed`, and each failed Wi-Fi attempt names the stage it reached
(`connect`, `handshake`, `verify`) with any pairing TLV error.

A device can also have a typed remote address (`remote_addresses.py`, stored as
`remote-addresses.json` in the app's home), such as its Tailscale name. Bonjour cannot cross a
mesh VPN, but this daemon connects to the device itself rather than through `remotepairingd`, so
no stand-in advertisement or relay is needed: the address is enough. Discovery checks it with
the same plain TCP connect every 10 s (5 s timeout, since a VPN path can take a moment to set
up), for devices with this tool's RemotePairing record only, whether or not Bonjour lists the
device. A reachable address goes ahead of the advertised ones in the worker's endpoints, so a
session opened through it survives the device leaving the local network. A typed port wins;
otherwise the port last advertised on the local network is used, then 49152. pymobiledevice3
allows one second for the connect, so a known endpoint that times out is retried once after a
longer plain connect succeeds. The address is set with `setRemoteAddress` (RPC), the inspector's
Remote access field or `phone-use remote-address`. iOS accepts a new connection only while the
device has joined some Wi-Fi; on cellular alone a new session cannot start. Offline tests cover
parsing, persistence, check cadence, endpoint order and the slow-connect retry; they do not
establish a physical device answering over Tailscale or a session crossing Wi-Fi to cellular.

`setSystemWifi` (USB only) sets lockdown's `EnableWifiConnections`, which is what
Finder's "Show this iPhone when on Wi-Fi" changes. It gives macOS its own Wi-Fi
route through `usbmuxd`, independent of this tool's RemotePairing record; USB
probes report it as `systemWifi`.

Offline tests cover discovery without prior records, address fallback without
replaying consent, failed code verification, cancellation, timeout, client
ownership, and USB session preservation. They do not establish physical-device
pairing, local network permission attribution, or Wi-Fi video/input acceptance.

## Android input ownership

PhoneUseKit does not use MaaFramework. Each Android worker starts a private scrcpy 3.3.4
server with `video=false` and `control=true` (`android_control.py`) when the device opens,
and keeps that one control socket for the worker's life. Without video, scrcpy injects
positional events at raw display coordinates of display 0, so the worker sends native
screenshot pixels. Touches use scrcpy's generic-finger pointer; taps hold for 50 ms and swipes
are interpolated down/move/up sequences. The fingers of a multi-touch gesture have pointer ids of
their own, up to scrcpy's ten; the worker paces them, and scrcpy combines the ones that are down
into one event. Keys send down and up keycode events. Injection is
not acknowledged, so the worker still verifies input permission (`input keyevent 0`) before
the first input and checks display geometry before every coordinate-bearing event. A channel
that ends is restarted on the next input; a failed lift still frees the held touch. The
control server is announced and cleaned up exactly like the video server: its own forward,
temporary jar and PID, killed only while it carries the worker's private marker.

The preview can turn the phone's own panel off while video and input carry on
(`setDisplayPower`, scrcpy's `SET_DISPLAY_POWER`). Android keeps running as if the display
were on, so the lock state still reads it as awake. The panel lights again when the user turns
it back on, the last preview client leaves, the worker closes, or the device sleeps: a wake
lights it anyway, so the preview stops keeping it off and the worker ends that control channel
without lighting a sleeping display (scrcpy would otherwise turn the panel off again after
every POWER or WAKEUP key it injects). The control server runs with `cleanup=true`, so
scrcpy's clean-up process lights an awake panel if the server dies while it is off. iPhones
and iPads cannot do this: their capture stops sending frames once the display sleeps.

Screenshots use `adb exec-out screencap` (raw RGBA/BGRA, 12- or 16-byte header) encoded as
PNG on the Mac; app launches use `monkey` for packages and `am start -n` for activities, so
neither needs input permission.

Sessions of the same app share the worker. Every touch request carries its session's `owner`.
A held touch can only be moved or lifted by the session that pressed it, so closing the
preview, or a rejected preview gesture, never lifts a finger held by another session. Rotation
and worker shutdown still release input unconditionally.

Screenshots and coordinate-bearing input also carry the session's `geometryID`, which the
worker issued. A worker stops when its phone drops off ADB, and the next command for the phone
starts a new one, which rejects tokens it never issued with `sessionExpired` (a token from its
own earlier geometry stays `displayChanged`). `DeviceHub` therefore reuses a cached Android
session only while the device lists `session: open` and the daemon has not reported it expired;
otherwise it closes that session and opens a new one, so reconnecting from MCP, the CLI or the
preview gets working geometry.

Coordinate-bearing input checks the live default-display viewport from `dumpsys input`
instead of taking a screenshot before each touch sample. Some phones take over a second
to capture a frame, which delays clicks and turns continuous drags into long presses.
The metadata check validates dimensions and rotation against the opened session,
including 180-degree turns. A failed check rejects input and releases that owner's
contact; it never guesses an orientation or replays the gesture. Screenshots remain
native-resolution operations for preview fallback and automation recognition.

The preview's Android frame uses modest corners rather than the iPhone's. When a session
opens, the worker reads the built-in panel's display cutouts once from `dumpsys display`
(the physical display matching the input viewport's `local:` id, in its natural
orientation) and reports them upright with the display info. The frame draws each punch hole
or notch over the screen and turns it with the device. A panel with no cutout shows a
front camera in the top bezel instead, so an upside-down phone looks different from an
upright one. Reading the cutouts is best effort: failing to read them never blocks the session.

## iOS Simulator

Custom, active or previously used available iOS and iPadOS simulators join the shared device list
with `platform: ios`, `connection: simulator` and a `simulator:<UDID>` identifier, so the app, CLI and MCP see
an iOS device. `simulator.py` lists them with `xcrun simctl list devices available -j`, at most
every three seconds; a few consecutive `simctl` failures are tolerated before simulators are
removed from the list. Custom simulators appear before first boot. Discovery reads the device set’s
`DefaultDevices` mapping to hide unused Xcode defaults. When that mapping cannot be read,
it falls back to usage history. Usage is detected from
`lastUsedAt` / `lastBootedAt` in the listing or the device's `device.plist`. Starting one in
Simulator or Xcode makes it discoverable. Deleted simulators are removed on the next
successful discovery. Only booted simulators are `ready`; visible shut-down
simulators remain in the sidebar's Available section with `state: disconnected` and their
`simulatorState`. No pairing,
Developer Mode or disk image applies. The shared window shows a device illustration,
name, OS version and Start button. Starting runs `simctl bootstatus <UDID> -b` with a
three-minute deadline and continues into the preview as discovery reports readiness.
Failures offer Retry. Cancel or changing selection stops the waiter and prevents a late
completion from opening a preview; it does not shut down the simulator. Discovery and
selection never boot a simulator, and shutting down an existing preview requires another
explicit Start. The
daemon starts no worker for them, acknowledges `openDevice` without one, and rejects Apple
device services, mirroring and Android RPC for simulator identifiers.

`DeviceSession` drives a simulator in its own process through
`Platforms/Simulator`. `CoreSimulatorBridge` loads Xcode's CoreSimulator and SimulatorKit at
runtime (from `DEVELOPER_DIR`, `xcode-select -p`, or `/Applications/Xcode.app`) and is the
only code that touches their private interfaces. On CoreSimulator 1155.4 and later, touches,
buttons and keyboard events use a persistent XPC connection to the simulator's DTUHID digitizer
service, with a bounded liveness round trip before accepting input. A lookup or send callback
alone is insufficient: modern guests can silently drop the legacy Indigo channel. Older
CoreSimulator versions use `SimDeviceLegacyHIDClient` with the Indigo messages Simulator.app builds: single-finger mouse
events on the touchscreen target, Home and side-button event sources, and consumer-page usages
for volume, Siri and the Action button. Back and app switch remain Android-only. Apps launch with
`simctl launch --terminate-running-process`.

The preview layer shows the main display's framebuffer IOSurface and refreshes on each damage
report. CoreSimulator returns remote proxies that marshal callback arguments from the block's
type encoding, so the damage block takes an object. A headless simulator may not update the
surface while nobody observes it; screenshots read the surface only after the session's own
registration has seen a redraw, and otherwise capture with `simctl io screenshot`.
When Xcode offers `devicectl device orientation`, the simulator controls include left/right
90° rotation. Following DeviceHub, the primary toolbar button rotates Duo right and other
simulators left, with the matching directional icon. Both directions remain available in
the button's context menu and the compact device menu, with the primary direction first.
The session queries the initial physical orientation and uses the command's
reported orientation after each turn. Duo uses DeviceHub's `orientation-picker-control`
vendor report to update the virtual motion sensor; a BackBoard orientation override alone is
immediately superseded by that sensor. Its presets are `portrait`, `pud`, `landscape-left`
and `landscape-right`. Core Animation rotates the native IOSurface without
per-frame pixel copies; screenshots and normalized touches use the same displayed orientation.
The Duo inner panel adds its 90° mounting correction to the physical orientation, so unfolding
from a portrait cover displays the wide inner screen with matching touch coordinates.
Landscape dimensions therefore swap in `DeviceSession.display`. Physical iOS devices retain
their native portrait coordinate convention. A rotation or fold releases held touches and
finishes any active UI recording before changing geometry. Unsupported toolchains hide the
rotation controls.

`DeviceSession.uiTree`, `activate` and `typeText` provide simulator accessibility, US-keyboard input,
and Unicode input through a verified device clipboard paste. The AXP translator runs on a serial background queue with bounded callbacks and traversal;
selectors are resolved fresh and ambiguous matches fail. AX frames are UI points, distinct from
the native portrait screenshot coordinates. Element activation uses AX rather than guessing a
rotation transform. Text input validates the complete string before activation, releases keys on
failure and never replays partial input. The physical iOS adapter forwards hierarchy and selector
operations to `ios_ui.py` through the existing daemon. A bounded, serialized AX Audit session reads
`_AXHierarchyElementsAttribute` without focus walking; selectors are resolved and activated on the
same DTX connection. Inspector cleanup runs on success, failure and cancellation independently of
the persistent settings channel. Only development-signed foreground apps expose this hierarchy.
Physical trees omit unavailable geometry and value, and enabled state may be unknown. Truncated
trees cannot be used for selector actions. Physical `typeText` with a `clipboard` parameter has
`ios_keyboard.py` replace the general pasteboard through `com.apple.coredevice.pasteboardservice` on
the worker's tunnel and read back its primary type, before any focus or key. It then presses
Command-V and any trailing Return or Tab on a temporary virtual HID keyboard, so the active input
method cannot recompose the text. iOS 27 accepts that keyboard only while the worker's media stream
authenticates it; earlier systems accept it without one. A `pasteboardUnavailable` reply means
nothing was sent, and the app then types US-keyboard text as HID keys. Partial input is never replayed.
`readPasteboard` only pulls, and like the read-back above asks for the primary type of each item:
the service has no request for one other type, and loading them all can block it for minutes when
an app offers a type it cannot produce. A copy whose primary type is HTML or a link is therefore
turned into text by `pasteboard_text.py`, and an image is returned as it is, up to 32 MB in all so
that the reply fits in one line. Other content reads as empty text with its `types`. The service of
iOS 26.5 neither returns nor resolves a representation over 1 MiB, so such an image is reported
without its data, and it answers with an error, `pasteboardRefused`, instead of the content when the
copy came from another device through Universal Clipboard.
`writePasteboard` replaces the general pasteboard with the items of a property list and compares
their primary types with what it reads back. Its `file` parameter names a private file that the app
removes afterwards, because a request line holds at most 64 KB. The service accepts content over
1 MiB without an error and then drops it, so the app compresses larger images first.
Android selectors resolve against a fresh `uiautomator` dump (id is the resource-id, label the
content-desc or text) and tap the visible centre of the single match's frame through the same
input as a coordinate tap; truncated trees, disabled, frameless or off-screen matches are refused.
Its `typeText` taps a target first, sends `SET_CLIPBOARD` and `GET_CLIPBOARD` on the
worker's scrcpy control socket, pastes with `KEYCODE_PASTE` only after the clipboard reads back
unchanged, then presses trailing Enter or Tab. `writeClipboard` does the same up to the read-back,
with the text in a private file. The MCP contract and compatibility details are in [MCP.md](MCP.md).

Explicit physical iOS accessibility tests use `ios_accessibility.py` and the same per-device
audit lock with a separate channel isolated from the persistent settings channel.
`inspectAccessibility` walks inspector focus in either direction (which may scroll the screen) and
reads selected attributes while redacting secure fields. `auditAccessibility` checks device support
before requesting native tests and enriches each issue with Apple classification titles, detailed
descriptions, fix suggestions, parsed numeric frames, and WCAG contrast ratios, with optional
annotated screenshots rendered in Swift via `AccessibilityAnnotation`.
`AccessibilityInspectorSession` backs `navigateAccessibility` (persistent `first`/`last`/`next`/
`previous`/`current`/`stop` focus stepping, coordinate point inspection via
`deviceFetchElementAtNormalizedDeviceCoordinate:` + `deviceInspectorFocusOnElement:`, native visual
highlights, and developer-app `perform_action` with notification capture) and
`observeAccessibilityEvents` (focus/spoken/announcement capture around real VoiceOver HID gestures),
with idle auto-cleanup and automatic teardown before `describeUI`/`auditAccessibility`.
`run_accessibility_regression` orchestrates multi-setting accessibility sweeps via `DeviceSettings`
and always restores modified baseline settings on completion or error. Neither is used by preview
polling or selectors.

Release builds keep library validation; both frameworks are signed by Apple (`anchor apple`).
Offline tests cover discovery parsing, supervisor routing and input mapping;
`PHONEUSE_SIMULATOR_UDID` enables a read-only display and screenshot check against a booted
simulator. Touch delivery and the live preview were checked by hand on an iOS 27 simulator.

## Android emulators

The daemon lists every AVD in the AVD home (`ANDROID_AVD_HOME`, `ANDROID_USER_HOME`, or
`~/.android/avd`) while the SDK's `emulator` exists; the SDK is found from `ANDROID_HOME`,
`ANDROID_SDK_ROOT`, the SDK that holds adb, or `~/Library/Android/sdk`. One AVD is one row:

- Not booted: `avd:<name>`, `disconnected`, with `simulatorState` `Shutdown`, `Booting` or
  `Shutting Down`. The process in the AVD's `hardware-qemu.ini.lock` tells a live emulator from
  one that crashed; one that had booted before is shutting down.
- Booted (`sys.boot_completed`): its adb row `android:emulator-<port>`, named after the AVD. An
  emulator that asks for authorization keeps its adb row too.

Both rows carry `avd`, by which `DeviceSummary.isSameDevice` and `hasIdentifier` match them, and
`DeviceListModel` moves the selection, groups and a requested preview from one to the other. A
preview that ended because Android restarted returns after the boot. One that ended with a
shutdown does not, as with iOS simulators.

`AndroidEmulators.start` runs `emulator -avd <name> -qt-hide-window` in its own process group,
with its log in the app's log directory, and waits for the boot. Clients that start one AVD share
the process, and join an emulator started elsewhere. `AndroidEmulatorLifecycle` does the rest:

- Creating runs the SDK's `avdmanager`, which needs Java 17: Android Studio's own, `JAVA_HOME`, a
  registered one or Homebrew's. It then turns on the Mac keyboard, the GPU and the Play Store,
  which `avdmanager` leaves off. Names may use any language, so the AVD's ID keeps only the ASCII
  letters, digits and `._-` of the name.
- Renaming changes `avd.ini.displayname` alone, as moving the AVD's files would change its ID.
- Erasing deletes what Android Studio's Wipe Data does, everything but the configuration, the SD
  card and the initial user data. Deleting removes the ini file and then the folder. Both shut the
  emulator down first, and refuse a folder that is not an `.avd` with a `config.ini`.

## App sandbox files

`DeviceFiles` in PhoneUseKit provides read-only app-container access through CoreDevice on iOS and ADB on Android. MCP uses this service for `list_apps`, `list_sandbox_files`, `read_sandbox_file` and
`download_sandbox_file`. These operations resolve the shared device selection without
opening a video/input session. For iOS, CoreDevice must know the
device; daemon-only wireless pairing is not a fallback route for this feature.

Android lists installed packages and version codes for the current user and probes container
access with Android's `run-as`. The package name is the app identifier. File operations use
the package UID, standard Android shell utilities and binary-safe ADB shell transport.
Listings include dotfiles. Downloads read bounded byte ranges from regular files and reject
paths that leave the selected container or traverse a symbolic link.

On iOS, app availability comes from `containerAccessible`, not `builtByDeveloper`. Missing access
metadata stays unknown. Directory listings are non-recursive; devicectl's entry paths are
relative to the requested directory, and the service returns container-relative paths.
Absolute paths and parent traversal are rejected. Only regular readable files can be read or
downloaded; selected symlinks and directories are rejected. UTF-8 previews are limited to
64 KiB, including a second size check after copying. Downloads stage beside the chosen local
destination, publish after a successful copy, never replace an existing destination, and
clean partial copies on failure. No device-side mutation commands are exposed.

Offline tests cover path parsing, reported permissions, preview limits, download cleanup,
MCP validation/dispatch/pagination. Read-only
integration tests can be enabled with `PHONEUSE_SANDBOX_DEVICE`, `PHONEUSE_SANDBOX_APP`
and `PHONEUSE_SANDBOX_FILE`; they list the app/container and download the chosen file to
a temporary location, without launching or modifying the app. For Android, supply the full
`android:<serial>` identifier and the debuggable package name. An optional
`PHONEUSE_SANDBOX_SHA256` checks the downloaded bytes. With no device, set
`PHONEUSE_TEST_ANDROID_FINDER=1` to exercise a real read-only macOS mount against the
local ADB fixture in `test_android_sandbox.py`.

## Apple device workspace actions

Select a ready iPhone or iPad and choose **View Screen** to start mirroring. The workspace's
More menu can stop mirroring, and it adds Xcode actions only when the installed tool and
the selected device support them. These include restarting, renaming, showing the CoreDevice
mount in Finder, collecting a sysdiagnose, and removing the device's Xcode pairing. PhoneUse
also offers its app sandbox browser when CoreDevice can list apps. CarPlay requires the
standalone CarPlay Simulator app and a USB-connected iPhone.

Simulator power, rename, reset, and removal use Xcode's `simctl`. Show in Finder opens the
simulator's local directory. Erasing or removing a simulator asks for confirmation first.

## Apple device settings

The app's settings panel uses `DeviceSettings`, which picks one settings route per
iPhone, iPad, simulator or Android device. Recording chooses its transport separately.

- **Xcode (`devicectl`)**, when `devicectl help device settings appearance` lists the
  accessibility options (Xcode 27). It covers interface style, Liquid Glass, color filters, text
  size, Increase Contrast, Reduce Motion, Reduce Transparency, Show Borders, VoiceOver, audio
  routing and volume, and location scenarios; changes persist on the device.
  A physical device is used only if `devicectl device info appearance` answers for it, since
  CoreDevice may not know a device that only the daemon paired.
- **Device services**, for physical devices otherwise. The worker holds one
  `com.apple.accessibility.axAuditDaemon` channel (Increase Contrast, Reduce Motion, Reduce
  Transparency, Button Shapes shown as Show Borders, Grayscale, text size on a 0–1 slider over
  all twelve sizes) and one DVT `LocationSimulation` channel per fixed coordinate. The device
  keeps both only while their channel is open, so changes revert when the worker closes.
- **`simctl`**, for simulators on an older Xcode: `ui` appearance, Increase Contrast and content
  size, `location`, and `io recordVideo`.
- **adb** (`AndroidSettings`), for Android devices and emulators, as Settings and Developer options
  change them, so the changes persist: `cmd uimode night`, `font_scale` (iOS's default Large is 1.0),
  the three animation scales at 0 for Reduce Motion, `high_text_contrast_enabled` for Increase
  Contrast, the display daltonizer for color filters, and `debug.layout` with a
  `SYSPROPS_TRANSACTION` for Show Borders. Emulators take fixed locations through `emu geo fix`.
  The 9:41 status bar uses SystemUI demo mode and URLs open with an `ACTION_VIEW` intent.
  `AndroidDeviceManagement` restarts (`adb reboot`) and collects `adb bugreport` zips; for
  emulators see [Android emulators](#android-emulators).

Dual-screen simulators expose closed (0°), partially open (90°), and flat (180°) controls in
both apps through `DeviceSession.setPosture`. This follows Xcode DeviceHub's Pop plugin:
`IndigoVendorDefinedEvent`, vendor usage `0xFF61/0x5B`, carries an IOCF-serialized hinge command
on the simulator's dedicated vendor HID channel. It requires Xcode's modern DTUHID service.
The preview observes both framebuffers and selects the commanded panel (cover when closed,
inner otherwise), because this runtime can leave backlight metadata pointing at the cover.
Touch events carry that panel's screen ID; screenshots and recording use its display UUID.
Input pauses while SpringBoard settles the hinge, and changing posture finalizes any recording.
The preview animates the hinge and camera back during this interval unless Reduce Motion is on.
At 90°, both halves project the same live framebuffer. Pointer input crosses the hinge in
one continuous gesture and is mapped back to the flat display. Screenshots and recordings
keep the original panel geometry. `PHONEUSE_FOLDABLE_SIMULATOR_UDID`
enables the integration test that exercises all three postures on a booted Duo.

On physical iPhones and iPads, the native preview enables the same rotation controls when
Xcode can read the connected device’s orientation. The preview follows SpringBoard’s foreground
interface orientation rather than the physical pose, so a device held sideways in an app that stays
portrait is still shown upright; while open it polls this orientation, and after a left or right
turn through `devicectl device orientation rotate` it waits briefly for the app to follow. Only when
SpringBoard does not answer does it fall back to the reported pose. USB screen capture already
delivers upright frames that turn with the interface, so only native-orientation streams are
rotated. The bezel and saved UI screenshot turn together, and manual gestures map back to the
device’s native touch coordinates.

## Screen size

`DeviceSession.setScreenSize` changes the size apps lay out for, and nil restores the device's
own. The preview toolbar offers presets and a custom size, and MCP exposes it as
`set_screen_size`. Physical iPhones and iPads have no equivalent; the capability is reported as
unavailable there.

- **iOS simulators** (iOS 27 runtimes, Xcode 27) follow Xcode DeviceHub's Resize Mode.
  `devicectl device appResize start --preferred-size WxH` moves the foreground app onto the
  simulator's `Resizable` display and keeps it there while the command runs; `appResize set`
  changes the size in place, and interrupting `start`, as Ctrl+C does, returns the app to the
  device screen. Sizes are points and the app may clamp them. Right after a launch, `start` can
  fail with CoreDeviceError 24001 (no foreground application); the session retries for a few
  seconds. While the scene is shown, the preview, screenshots and touches use the Resizable
  display, and rotation and posture are refused. Its framebuffer IOSurface keeps the largest
  size (7680 × 4320); `screenProperties.regionOfInterest` gives the scene's pixel rectangle in
  its top-left corner. Screenshots copy only those pixels, encoders and the preview show a GPU
  crop, and touches are mapped back onto the whole display, which the digitizer addresses.
  Restoring the size, leaving the preview or closing the session ends Resize Mode.
  On the iOS 27.0 runtime SpringBoard occasionally aborts (an `SBSceneHandle` assertion) while
  moving an app onto or off the Resizable display, seen when the app was relaunched right after
  a session ended. The simulator resprings and then ends every new session immediately, with a
  maximum size of 0 × 0, until it reboots; the session reports that it ended.
  `PHONEUSE_RESIZABLE_SIMULATOR_UDID` enables the integration test on a booted iOS 27 simulator.
- **Android**: the worker applies `wm size WxH` (pixels) to the default display, waits until the
  input viewport shows the new size and stops changing, and issues a new geometry ID; the
  preview reopens video as after a turn. The override survives reboots, so the worker records
  the size it replaced (including an earlier override) and puts it back when its owner resets,
  restores the preview, or the worker closes. One session owns the override at a time. The
  panel letterboxes a logical display of another shape, so while overridden the worker reports
  the panel's natural orientation, which keeps a landscape-shaped size on an upright phone
  upright, and omits cutouts. `PHONEUSE_TEST_ANDROID_RESIZE_UDID`, with `PHONEUSE_SOCKET`
  naming a daemon that runs this code, enables the live test.

## Performance sampling

`DeviceSummary.performance()` returns one `DevicePerformance` sample; the app's Performance
panel polls it about once a second and MCP exposes it as `get_performance`. Neither needs the
screen preview. Whole-device CPU is a share of all cores; process CPU is a share of one core.

- **Android**: the daemon runs one `adb shell` script per sample. `top -n 2 -d 0.5` spans the
  interval; `/proc/stat`, the foreground app's `/proc/PID/stat` and its `dumpsys gfxinfo` frame
  counters are read on both sides of it, so CPU and frame rate are differences over about a
  second. Memory, battery and `thermalservice` status come from the same script.
- **Physical iOS**: the device worker streams Instruments' `sysmontap` (four process and six
  system attributes, which keeps `sysmond`'s own load low), the graphics service's Core Animation
  frame rate and GPU utilization, and the diagnostics relay's `IOPMPowerSource` every five
  seconds. Requests read the latest values; the channels close 20 seconds after the last one.
- **Simulators**: sampled in the calling process with libproc: every process below the
  simulator's `launchd_sim`, CPU time over half a second (converted from Mach ticks) and
  physical footprint. Simulators have no memory total, battery or thermal data.

## Crash reports and logs

`DeviceSummary.crashReports()`, `crashReport(_:)` and `saveCrashReport(_:to:)` read the reports a
device keeps; `startLogs()`, `readLogs()` and `stopLogs()` buffer its log. MCP exposes both. The
daemon serves every platform, and none needs the screen preview. A bundle identifier resolves to
the app's `.app` directory, which also matches its extensions and survives a reinstall.

- **Physical iOS reports**: the worker lists the crash report service over AFC and orders the files
  by the date in their name. The JSON header line tells the kind; memory reports are read in full
  to learn which processes were ended. Reports never change, so the worker keeps what it read.
  `pycrashreport` renders them, naming system frames from Xcode's device support files. The crash
  mover service is not used: it took ten seconds per call on iOS 26.5 and moved nothing.
- **Simulator reports**: written by the Mac to `~/Library/Logs/DiagnosticReports`; the coalition
  name carries the simulator's identifier. macOS took about 13 seconds to write one.
- **Android reports**: `dumpsys dropbox`. A vendor can turn DropBox off (it is empty on a nubia
  NX732J with Android 15); the daemon then groups `logcat -b crash` into reports.
- **Physical iOS logs**: `os_trace_relay`, unfiltered, about 1,000 lines a second on an idle iPhone
  and 2,800 with debug lines. The service can filter only by pid, so the worker filters by path to
  keep the first lines of a relaunched app. The debug flag is set only when debug or info is asked
  for, because it makes every process emit both.
- **Simulator logs**: `log stream` inside the simulator with a predicate. The session is ready once
  it prints its header, up to three seconds after launch.
- **Android logs**: `logcat` from the device's own clock, so nothing is lost while it starts. Lines
  are matched by the package's uid, which stays the same across restarts.

## ADB selection

`PHONEUSE_ADB` wins when set. Otherwise the daemon prefers a user-installed adb (PATH,
Android SDK, Homebrew) and uses the copy bundled under `PHONEUSE_ANDROID_ASSETS` only as
a fallback: adb clients restart a server of a different version, so a bundled adb that
differs from Android Studio's would keep dropping every device connection. ADB discovery
tolerates a few consecutive failures before treating Android devices as detached.
In development, `.build/android/platform-tools/adb` is the final fallback when no
bundled assets directory is configured. `setup-dev.sh` prepares this standalone copy;
Android Studio and PATH changes are not required.

## Android video

The pinned scrcpy server captures H.264 on the device. ADB forwards its socket to a
daemon-owned relay on `127.0.0.1`. The Swift Android stream consumes framed packets and
feeds an `AVSampleBufferDisplayLayer`; screenshots are not used to simulate video.
The video server has audio and control disabled; input belongs to the worker's separate
control channel. Screenshots for recognition remain native-resolution captures, so video
scaling does not change automation coordinates.

`startAndroidVideo` returns `{port, token}`. The consumer writes the token followed by
a newline before receiving scrcpy metadata and packets. `stopAndroidVideo` includes
the same token, so cleanup from an old preview cannot stop a newer one. The relay
accepts one authenticated consumer and cleans up its server, forward and temporary
device file when that consumer disconnects. An unused endpoint also expires.

The Swift stream succeeds only after VideoToolbox has decoded its first keyframe into
an image buffer. This also works before the UI attaches the display layer to a window.
Startup failure reports the cause and falls back to screenshot polling. Failure after
startup is reported through the shared stream error callback; the UI offers reconnect.
Stopping video does not close the input channel or release another session's
gesture. Closing the device worker closes both its control and video resources.

Packet sizes, startup waits and transport backpressure are bounded. Malformed data
fails the stream. SPS/PPS changes reset the H.264 format; a changed display aspect
ratio stops the preview to avoid sending coordinates for a stale orientation.
For a turn requested in the toolbar, the Android worker applies a temporary WindowManager
rotation override to the default display and verifies its actual viewport. It issues a new
geometry ID and the preview reopens video for that geometry. Positional input from older
sessions requires a reconnect. Leaving the preview or closing the worker restores the prior
user rotation and app-orientation policies. On multi-display phones screenshots explicitly
target the default viewport’s physical display ID. Native
screenshot geometry checks validate captures, while live display metadata checks protect
input even when a rotation preserves the dimensions.

## Dependencies and checks

`scripts/android-assets.json` pins both the official macOS Platform-Tools ZIP and the
scrcpy server, with upstream URLs, checksums and license provenance.
`scripts/setup-dev.sh` invokes `prepare-android-tools.py --download` and
`prepare-android-video.py --download` explicitly. Verified downloads and extracted
files are reused under `.build/android/`; `--archive` can prepare ADB from the same
pinned ZIP without network access. Both the ZIP and extracted ADB, runtime library,
upstream `NOTICE.txt` and `source.properties` are checked against pinned SHA-256s.

`build-app.sh` checks Android assets before starting Xcode. Release embedding stays
offline and copies only ADB, its runtime library and upstream notices, then signs the
Mach-O files. The default build uses the prepared pinned copy rather than whichever
SDK happens to be installed. An explicit `PHONEUSE_ADB` preserves the custom-tool
build override (including its adjacent library and notice files); this override is
outside the pinned asset checks. Runtime ADB selection still prefers the user's SDK
to avoid restarting an existing ADB server with a different version.

Daemon tests cover routing, authentication, timeouts and cleanup. Swift tests cover
framing, H.264 configuration, geometry and stream cancellation. Hardware checks are
kept separate so offline regression tests never inject input into a connected phone.

### Finder sandbox volumes

PhoneUse's toolbar More menu exposes “App Sandbox…”, which opens the shared `DeviceFilesPanel`
app picker, then opens
an actual Finder volume instead of embedding a custom file browser. `DeviceSandboxVolumes`
calls the daemon's `mountSandbox`, `sandboxMounts` and `unmountSandbox` RPCs. Physical iOS devices and authorized Android devices/emulators are supported.
On iOS, listing/ejecting mounts does not create a worker; mounting reuses
the device worker's RSD connection and opens House Arrest for the selected app. It requires
no screen/video session. The app list still comes from CoreDevice; its reported access flag
is a hint, while House Arrest determines whether the container can actually be mounted.

Android mounts use the same read-only DAV server and mount lifecycle with an ADB-backed file
provider. The daemon owns the mounts independently of its screen worker and closes them after
disconnection. Each mounted volume stays bound to its original Android user and package.

`sandbox_mounts.py` serves AFC through pymobiledevice3's existing WebDAV dependencies on
an ephemeral loopback port. Each volume has a random URL prefix; RPC replies expose only
mount ID, bundle ID and local path. The provider and macOS mount are read-only, and an ASGI
guard rejects writes, traversal, unknown URL prefixes and recursive PROPFIND requests.
`mount_webdav -S` enables system-managed cleanup when the server disappears. A worker
watcher closes the file service after Finder ejects the volume; normal worker shutdown also
unmounts volumes before closing the tunnel. A busy explicit eject keeps the server alive so
users can close files and retry. No Samba, FUSE, device-side agent or additional daemon is
installed. Finder may cache data; eject/remount to refresh files changed by the running app.

Tests cover the HTTP guard, mount reuse/failure/cancellation/shutdown, Finder eject detection,
RPC routing and late UI results after dismissing/changing devices. The Python opt-in test
uses the same `PHONEUSE_SANDBOX_DEVICE`, `PHONEUSE_SANDBOX_APP`, `PHONEUSE_SANDBOX_FILE`
variables to mount through RSD, list/read a real file, check the filesystem read-only flag,
and unmount. Run it with `PYTHONPATH=Daemon .venv-daemon/bin/python -m unittest discover
-s Daemon/tests -p test_sandbox_mounts.py -v`.

The picker loads real PNG app icons through `appIcon` and SpringBoard's `getIconPNGData`
over the same RSD connection. Requests are serialized, bounded to 512 KiB per icon, and
cached in worker memory by bundle ID/version (up to 128 entries). Rows load asynchronously
and use a placeholder on failure; missing icons do not block app selection or mounting.
