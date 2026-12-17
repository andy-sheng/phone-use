import PhoneUseRemote
import SwiftUI

/// The device's live screen with the other shown devices in a stack of small windows, or any
/// number of devices on the stage, with hardware buttons, keyboard, clipboard, sound, rotation,
/// screenshots and recording. Controls act on the focused device.
struct RemoteScreenView: View {
    @ObservedObject var connection: MacConnection
    /// Set when the screen is a window of its own: closing it closes the window.
    var closeWindow: (() -> Void)?
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var keyboard = false
    @State private var videoSize = CGSize.zero
    /// Picture sizes of devices shown at once.
    @State private var paneSizes: [String: CGSize] = [:]
    /// Full screen puts the picture edge to edge with every action behind a floating ball;
    /// otherwise the picture sits between a header and a row of buttons. Remembered. iPad starts
    /// with its buttons in sight, where a pointer and keyboard look for them.
    @AppStorage("remoteScreenFullScreen") private var isFullScreen = UIDevice.current.userInterfaceIdiom != .pad
    /// The floating ball's menu is open.
    @State private var menuOpen = false
    @State private var addingDevices = false
    @StateObject private var pictureInPicture = PictureInPicture()
    @State private var leftApp = false
#if DEBUG
    @AppStorage("showStreamStatistics") private var showStatistics = true
#endif

    private var screen: MacConnection.Screen? { connection.screen }
    private var capabilities: RemoteDeviceCapabilities? { screen?.capabilities }
    private var isOpen: Bool {
        connection.state == .connected && capabilities != nil && screen?.closedReason == nil
    }
    /// Whether more than one device is shown, together or in windows.
    private var showsSeveral: Bool { connection.showsSeveral }
    /// Whether the screen shows every shown device together, in either style.
    private var staged: Bool { connection.isStaged }
    /// The stage with every device the same size, each pane its own picture.
    private var grid: Bool { connection.isGridStage }
    private var primary: Bool { connection.isPrimaryStage }
    private var focusedSize: CGSize {
        grid ? screen.flatMap { paneSizes[$0.deviceID] } ?? .zero : videoSize
    }
    private var hasPicture: Bool { isOpen && focusedSize != .zero }
    /// In full screen, while there is a picture to control, every action sits behind the
    /// floating ball, which the user can move off whatever they need to touch. With several
    /// devices it stays for the layout and the other devices. Without either, a button to
    /// shrink or close shows instead.
    private var showsBall: Bool { hasPicture || (showsSeveral && connection.state == .connected) }
    /// Whether devices can be added to those shown: any Mac that shows several at once.
    private var canAdd: Bool { connection.canShowSeveral && connection.state == .connected }
    /// Picture in Picture shows one device, so it is offered only while one is shown.
    private var showsPictureInPictureButton: Bool {
        pictureInPicture.isActive || (!showsSeveral && hasPicture && pictureInPicture.isPossible)
    }
    /// Outside a window of its own, the screen can shrink into small windows over the device list.
    private var canMinimize: Bool { closeWindow == nil }
    /// A narrow header leaves the screenshot to the More menu when it has the layout and add buttons.
    private var headerHasScreenshot: Bool { horizontalSizeClass == .regular || !showsSeveral }

    /// An iPad window with room both ways, unlike an iPhone on its side or a narrow iPad window.
    private var isRoomy: Bool { horizontalSizeClass == .regular && verticalSizeClass == .regular }

    var body: some View {
        GeometryReader { geometry in
            let topInset = geometry.safeAreaInsets.top
            let wide = geometry.size.width > geometry.size.height
            ZStack {
                // On iPad the stage's previews take one side, so its buttons go below.
                workspace(sideControls: isRoomy ? !primary && controlsFitBeside(in: geometry.size)
                                                : verticalSizeClass == .compact,
                          safeArea: geometry.safeAreaInsets)
                if isFullScreen {
                    ScreenPart { AnyView(statusLayer(fullScreenTopInset: topInset)) }
                }
                if isFullScreen && menuOpen {
                    // The picture stays still under the menu; tapping outside closes it.
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { menuOpen = false }
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
                if isFullScreen {
                    ScreenPart { AnyView(floatingMenu(wide: wide)) }
                }
            }
        }
        .background(Color(white: 0.035).ignoresSafeArea())
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.86),
                   value: menuOpen)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: isFullScreen)
        .tint(MobileTheme.mint)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .focusedSceneValue(\.remoteScreen, commands)
        .sheet(isPresented: $addingDevices) {
            AddDevicesSheet(connection: connection, showList: canMinimize ? { minimize() } : nil)
        }
        .onAppear {
            ScreenWakeLock.acquire()
            pictureInPicture.onFailure = { [connection] _ in connection.show("无法开始画中画") }
            // The picture will not come back without the user, so a floating window would only freeze.
            pictureInPicture.stop(when: connection.$state.combineLatest(connection.$screen).map { state, screen in
                if case .failed = state { return true }
                return screen?.closedReason != nil
            })
        }
        .onDisappear {
            ScreenWakeLock.release()
            keyboard = false
            menuOpen = false
        }
        .onChange(of: isOpen) { _, open in
            if !open { keyboard = false }
        }
        .onChange(of: isFullScreen && showsBall) { _, shows in
            if !shows { menuOpen = false }
        }
        .onChange(of: capabilities?.keyboard) { _, available in
            if available != true { keyboard = false }
        }
        .onChange(of: hasPicture && !showsSeveral, initial: true) { _, showing in
            pictureInPicture.startsAutomatically = showing
        }
        .onChange(of: connection.focusedID) { _, _ in
            // Typing goes to the focused device; tapping another one puts the keyboard away.
            keyboard = false
            // A new large picture has no size until its first frame.
            if !grid { videoSize = .zero }
        }
        .onChange(of: connection.layoutChoice) { _, _ in
            // Each layout draws the devices in views of its own, which wait for their first frames.
            keyboard = false
            videoSize = .zero
            paneSizes = [:]
        }
        .onChange(of: showsSeveral) { _, several in
            if several { pictureInPicture.stop() }
        }
        .onChange(of: pictureInPicture.isActive) { _, active in
            if active {
                keyboard = false
                menuOpen = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                leftApp = true
            case .active:
                // Coming back means controlling the device, which needs the picture here.
                if leftApp { pictureInPicture.stop() }
                leftApp = false
            default:
                break
            }
        }
    }

    /// On iPad the buttons sit beside the pictures or below them, wherever they take less from
    /// the pictures: a phone's tall picture leaves room at its sides in either orientation, a
    /// tablet's or a turned phone's leaves it below.
    private func controlsFitBeside(in size: CGSize) -> Bool {
        let count = grid ? connection.screens.count : 1
        let aspect = grid ? paneAspect
            : videoSize.width > 0 && videoSize.height > 0 ? Double(videoSize.height / videoSize.width) : 2.16
        let width = Double(size.width)
        let height = Double(size.height) - Self.headerHeight - (grid ? Self.deviceBarHeight : 0)
        func pictureWidth(_ width: Double, _ height: Double) -> Double {
            let grid = RemoteGrid.fitting(count, aspect: aspect, width: width, height: height, spacing: 4)
            return grid.cell(width: width, height: height, spacing: 4, aspect: aspect).width
        }
        return pictureWidth(width - Self.railSpace, height) >= pictureWidth(width, height - Self.buttonRowSpace)
    }

    /// The picture, between a header and a row of buttons (or beside a rail in landscape), or
    /// alone across the whole screen. On iPad the header stays above a rail too.
    private func workspace(sideControls: Bool, safeArea: EdgeInsets) -> some View {
        // Edge to edge, the small windows keep clear of the camera and the Home indicator themselves.
        let windowInsets = isFullScreen && !staged ? safeArea : EdgeInsets()
        return VStack(spacing: 0) {
            if !isFullScreen && (!sideControls || isRoomy) { ScreenPart { AnyView(header) } }
            if !isFullScreen && grid { ScreenPart { AnyView(deviceBar) } }
            HStack(spacing: 0) {
                // Keep one video view and first responder when the layout changes.
                ScreenPart { AnyView(video) }
                    .overlay {
                        if !isFullScreen { ScreenPart { AnyView(statusLayer(fullScreenTopInset: nil)) } }
                    }
                    // The other devices float over the picture, clear of the header and buttons.
                    .overlay {
                        if connection.layout == .focused && showsSeveral {
                            FloatingWindowsLayer(connection: connection, insets: windowInsets)
                        }
                    }
                    // One device fills the screen; several keep their outlines inside the safe area.
                    .ignoresSafeArea(.container, edges: isFullScreen && !staged ? .all : [])
                // On iPad the header has the close button, so the rail waits for the controls.
                if !isFullScreen && sideControls && (isOpen || !isRoomy) {
                    let labeled = isRoomy
                    ScreenPart { AnyView(sideBar(labeled: labeled)) }
                }
            }
            if !isFullScreen && !sideControls && isOpen { ScreenPart { AnyView(controlRow) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The buttons under the picture.
    private var controlRow: some View {
        HStack(spacing: 4) { controls(compact: false) }
            .padding(5)
            .frame(maxWidth: 480)
            .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 24))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    /// Status over the picture; only the recording timer and the close button take touches.
    /// In full screen the top row sits beside a camera cutout, over the device's status bar.
    private func statusLayer(fullScreenTopInset topInset: CGFloat?) -> some View {
        let barTop = max(4, ((topInset ?? 0) - Self.buttonSize) / 2)
        return VStack(spacing: 6) {
            if let topInset {
                HStack(spacing: 6) {
                    if !showsBall { leadingButton(onPicture: true) }
                    recordingIndicator
                    Spacer(minLength: 0)
                }
                .frame(height: Self.buttonSize)
                .padding(.horizontal, 10)
                .padding(.top, barTop)
                .padding(.bottom, max(0, topInset - barTop - Self.buttonSize))
            } else {
                recordingIndicator
            }
            // With every device the same size, each pane shows its own agent.
            if !grid && isOpen && !pictureInPicture.isActive, let occupant {
                AgentBanner(occupant: occupant)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
#if DEBUG
            if hasPicture && showStatistics && !pictureInPicture.isActive {
                DebugStatsHUD(store: connection.debugStats, overUSB: connection.overUSB)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
#endif
            Spacer(minLength: 0)
            if let notice = connection.notice {
                NoticeView(text: notice).allowsHitTesting(false)
            }
        }
        .padding(.top, topInset == nil ? 8 : 0)
        .ignoresSafeArea(.container, edges: topInset == nil ? [] : .top)
        .animation(reduceMotion ? nil : .smooth, value: connection.notice)
        .animation(reduceMotion ? nil : .smooth, value: connection.recordingStartedAt)
        .animation(reduceMotion ? nil : .smooth, value: occupant?.name)
    }

    /// The agent operating the focused device on the Mac.
    private var occupant: RemoteOccupant? { connection.occupant(of: screen?.deviceID) }

    @ViewBuilder
    private var recordingIndicator: some View {
        if let startedAt = connection.recordingStartedAt {
            RecordingIndicator(startedAt: startedAt) { connection.stopRecording() }
                .transition(.opacity)
        }
    }

    // MARK: Header and button row

    private var header: some View {
        HStack(spacing: 8) {
            leadingButton(onPicture: false)
            if horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize,
               let device = connection.devices.first(where: { $0.id == screen?.deviceID }) {
                DeviceIcon(device: device, size: 32)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(screen?.name ?? "设备画面")
                    .font(.headline)
                    .lineLimit(1)
                Text(connection.hostName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if canAdd { addButton }
            if showsSeveral { layoutButton }
            if isOpen {
                if headerHasScreenshot {
                    Button {
                        connection.send(.screenshot)
                    } label: {
                        HeaderIcon(symbol: "camera")
                    }
                    .accessibilityLabel("保存设备截图")
                }
                if showsPictureInPictureButton { pictureInPictureButton }
                fullScreenButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    /// One device large with the others in small windows, or the stage in either style.
    private var layoutButton: some View {
        Menu {
            LayoutChoices(current: connection.layoutChoice, choose: chooseLayout)
        } label: {
            HeaderIcon(symbol: connection.layoutChoice.symbol)
        }
        .accessibilityLabel("布局")
        .accessibilityValue(connection.layoutChoice.title)
        .systemMenuColors()
    }

    private var addButton: some View {
        Button(action: openAddDevices) {
            HeaderIcon(symbol: "plus")
        }
        .accessibilityLabel("添加设备")
        .accessibilityHint("同时显示更多设备，或启动模拟器")
    }

    private func chooseLayout(_ choice: RemoteLayoutChoice) {
        keyboard = false
        menuOpen = false
        connection.setLayout(choice)
    }

    private func openAddDevices() {
        keyboard = false
        menuOpen = false
        addingDevices = true
    }

    /// Shrinks the devices into small windows over the device list, to start or open more.
    private func minimize() {
        keyboard = false
        menuOpen = false
        // The picture moves into a small window; it cannot also play over other apps.
        pictureInPicture.stop()
        connection.minimize()
    }

    private func closeAll() {
        keyboard = false
        menuOpen = false
        connection.closeScreen()
    }

    /// The devices shown at once, above their pictures.
    private var deviceBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            deviceChips.padding(.horizontal, 12)
        }
        .frame(height: Self.deviceBarHeight)
    }

    /// The controls along the trailing edge: icons alone beside an iPhone's landscape picture;
    /// with their titles on iPad, under a header that has the rest.
    private func sideBar(labeled: Bool) -> some View {
        VStack(spacing: 4) {
            if !labeled { leadingButton(onPicture: false) }
            if !labeled && canAdd { addButton }
            if !labeled && showsSeveral { layoutButton }
            if isOpen {
                // Always reachable when the landscape keyboard shortens the rail.
                if !labeled { keyboardButton(compact: true) }
                ScrollView {
                    VStack(spacing: 4) {
                        if !labeled {
                            if showsPictureInPictureButton { pictureInPictureButton }
                            fullScreenButton
                        }
                        controls(compact: !labeled)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(4)
        .frame(width: labeled ? Self.labeledRailWidth : 52)
        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 24))
        .padding(6)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var fullScreenButton: some View {
        Button {
            setFullScreen(true)
        } label: {
            HeaderIcon(symbol: "arrow.up.left.and.arrow.down.right")
        }
        .accessibilityLabel("全屏")
        .accessibilityHint("画面铺满屏幕，操作收进可拖动的悬浮球")
    }

    private func setFullScreen(_ fullScreen: Bool) {
        keyboard = false
        menuOpen = false
        isFullScreen = fullScreen
    }

    private var pictureInPictureButton: some View {
        Button {
            keyboard = false
            pictureInPicture.toggle()
        } label: {
            HeaderIcon(symbol: pictureInPicture.isActive ? "pip.exit" : "pip.enter")
        }
        .accessibilityLabel(pictureInPicture.isActive ? "退出画中画" : "画中画")
        .accessibilityHint(pictureInPicture.isActive ? "回到这里显示设备画面" : "在其他 App 上方显示设备画面")
    }

    private func toggleKeyboard() {
        if let capabilities, !capabilities.keyboard {
            connection.show(capabilities.keyboardUnavailableReason ?? "这台设备不支持键盘输入")
        } else {
            keyboard.toggle()
        }
    }

    private func startRecording() {
        connection.startRecording()
    }

    /// Closes the window when the screen has one of its own. Otherwise closes the stage, or the
    /// large device, leaving any others in their small windows.
    private func close() {
        keyboard = false
        menuOpen = false
        if let closeWindow {
            closeWindow()
        } else if staged || !showsSeveral {
            connection.closeScreen()
        } else if let screen {
            connection.stopShowing(screen.deviceID)
        }
    }

    private var closeTitle: String {
        closeWindow != nil ? "关闭窗口" : "关闭设备画面"
    }

    /// Moves the devices shown here into a window of their own, for Split View and Stage Manager.
    private func moveToWindow() {
        let deviceIDs = connection.screens.map(\.deviceID)
        guard !deviceIDs.isEmpty else { return }
        openWindow(value: DeviceWindowValue(hostID: connection.host.hostID, deviceIDs: deviceIDs))
        // Every device moves, including those in small windows.
        keyboard = false
        menuOpen = false
        connection.closeScreen()
    }

    /// The Device menu's view of this screen, for the window in front.
    private var commands: RemoteScreenCommands? {
        guard connection.isShowing else { return nil }
        return RemoteScreenCommands(
            buttons: capabilities?.buttons ?? [], canRotate: capabilities?.canRotate == true, isOpen: isOpen,
            isRecording: connection.isRecording, keyboardShown: keyboard, canPlaySound: canPlaySound,
            soundPlaying: soundPlaying, isFullScreen: isFullScreen, canMinimize: canMinimize,
            layout: showsSeveral ? connection.layoutChoice : nil,
            devices: connection.screens.map { .init(id: $0.deviceID, name: $0.name) },
            focusedID: screen?.deviceID, perform: perform)
    }

    private func perform(_ command: RemoteScreenCommand) {
        menuOpen = false
        switch command {
        case .press(let button): connection.send(.press(button: button))
        case .rotate(let rotation): connection.send(.rotate(rotation))
        case .screenshot: connection.send(.screenshot)
        case .toggleRecording: if connection.isRecording { connection.stopRecording() } else { startRecording() }
        case .toggleKeyboard: toggleKeyboard()
        case .paste: connection.pasteToDevice()
        case .copy: connection.copyFromDevice()
        case .toggleSound: connection.toggleAudio()
        case .focus(let deviceID):
            // Alone, the chosen device comes up and the one it replaces tops the stack of small windows.
            if connection.layout == .focused { connection.expand(deviceID) } else { connection.focus(deviceID) }
        case .toggleFullScreen: setFullScreen(!isFullScreen)
        case .minimize: if canMinimize { minimize() }
        case .setLayout(let choice): chooseLayout(choice)
        case .toggleStage:
            keyboard = false
            connection.toggleStage()
        case .toggleStageStyle:
            keyboard = false
            connection.toggleStageStyle()
        case .addDevices: if canAdd { openAddDevices() }
        case .close: close()
        }
    }

    private func keyboardButton(compact: Bool) -> some View {
        Button {
            toggleKeyboard()
        } label: {
            ControlLabel(title: keyboard ? "收起" : "键盘", symbol: keyboard ? "keyboard.chevron.compact.down" : "keyboard",
                         compact: compact, selected: keyboard)
        }
        .accessibilityLabel(keyboard ? "收起键盘" : "显示键盘")
    }

    @ViewBuilder
    private func controls(compact: Bool) -> some View {
        let buttons = capabilities?.buttons ?? []
        ForEach(Self.navigationButtons.filter { buttons.contains($0.name) }, id: \.name) { button in
            Button {
                connection.send(.press(button: button.name))
            } label: {
                ControlLabel(title: button.title, symbol: button.symbol, compact: compact)
            }
            .accessibilityLabel(button.title)
        }
        if !compact {
            keyboardButton(compact: false)
            Menu {
                clipboardActions
            } label: {
                ControlLabel(title: "剪贴板", symbol: "doc.on.clipboard", compact: false)
            }
            .accessibilityLabel("剪贴板")
            .systemMenuColors()
            if canPlaySound { soundButton(compact: false) }
        }
        Menu {
            Section(screen?.name ?? "设备画面") {
                if compact || !headerHasScreenshot {
                    Button("保存设备截图", systemImage: "camera") { connection.send(.screenshot) }
                }
                if connection.isRecording {
                    Button("停止录屏", systemImage: "stop.circle") { connection.stopRecording() }
                } else {
                    Button(showsSeveral ? "录制全部设备（同框）" : "录制屏幕", systemImage: "record.circle", action: startRecording)
                }
                if compact && canPlaySound {
                    Button(soundPlaying ? "关闭声音" : "播放设备声音",
                           systemImage: soundPlaying ? "speaker.slash" : "speaker.wave.2") { connection.toggleAudio() }
                }
            }
            if compact {
                clipboardActions
            }
            if capabilities?.canRotate == true {
                Section {
                    Button("向左旋转", systemImage: "rotate.left") { connection.send(.rotate(.left)) }
                    Button("向右旋转", systemImage: "rotate.right") { connection.send(.rotate(.right)) }
                }
            }
            moreActions
            if closeWindow == nil && !showsSeveral {
                Section {
                    Button(closeTitle, systemImage: "xmark", action: close)
                }
            }
        } label: {
            ControlLabel(title: "更多", symbol: "ellipsis", compact: compact)
        }
        .accessibilityLabel("更多设备操作")
        .systemMenuColors()
    }

    private func soundButton(compact: Bool) -> some View {
        Button {
            connection.toggleAudio()
        } label: {
            ControlLabel(title: soundPlaying ? "静音" : "声音", symbol: soundPlaying ? "speaker.wave.2.fill" : "speaker.slash",
                         compact: compact, selected: soundPlaying)
        }
        .accessibilityLabel(soundPlaying ? "关闭设备声音" : "播放设备声音")
        .accessibilityHint("设备的声音会在 \(ThisDevice.name) 上播放，设备本身暂时静音")
    }


    private var video: some View {
        ZStack {
            Color.black
            canvas()
            if pictureInPicture.isActive {
                ScreenStatus(title: "设备画面正在画中画中显示", symbol: "pip",
                             action: ("在此显示", pictureInPicture.stop))
                    .background(Color.black)
            }
        }
        .clipped()
    }

    /// The pictures in the current layout. Each layout is a view of its own, built apart from
    /// the screen's body (see `ScreenPart`), and each device has one picture at a time.
    private func canvas() -> AnyView {
        if staged && connection.state != .connected { return AnyView(status) }
        switch connection.layout {
        case .windows:
            // The screen is going away; the small windows over the device list show the devices,
            // and a picture here would take a device's video from its window.
            return AnyView(Color.black)
        case .stage where grid:
            return AnyView(EqualStage(connection: connection, keyboard: $keyboard, sizes: $paneSizes, aspect: paneAspect)
                .padding(4))
        case .stage where primary:
            return AnyView(PrimaryStage(connection: connection, main: AnyView(mainPicture)))
        default:
            return AnyView(mainPicture)
        }
    }

    /// The focused device's picture with its status, alone or as the stage's large device.
    private var mainPicture: some View {
        ZStack {
            Color.black
            if let deviceID = screen?.deviceID {
                VideoSurface(connection: connection, deviceID: deviceID, pictureInPicture: pictureInPicture,
                             keyboard: $keyboard, videoSize: $videoSize,
                             capturesHardwareKeyboard: !pictureInPicture.isActive)
                    .id(pictureInPicture.surface)
                    // Picture in Picture shows this layer, so keep it visible while the window is open.
                    .opacity(hasPicture || pictureInPicture.isActive ? 1 : 0)
                    .allowsHitTesting(hasPicture && !pictureInPicture.isActive)
                    .id(deviceID)
                    // Text dragged from another app goes into the device's focused field.
                    .dropDestination(for: String.self) { texts, _ in
                        guard hasPicture else { return false }
                        connection.paste(texts.joined(separator: "\n"))
                        return true
                    }
            }
            status
        }
        .overlay(alignment: .top) {
            if showsLockScreen { LockedBadge().padding(.top, 12) }
        }
        .animation(.smooth(duration: 0.25), value: showsLockScreen)
    }

    /// How much taller than wide the cells are: the tallest picture shown, a phone's until one arrives.
    private var paneAspect: Double {
        connection.screens.compactMap { paneSizes[$0.deviceID] }
            .filter { $0.width > 0 && $0.height > 0 }
            .map { Double($0.height / $0.width) }
            .max() ?? 2.16
    }

    // MARK: Floating ball

    @ViewBuilder
    private var ballLabel: some View {
        if keyboard {
            // Typing leaves no other way to put the keyboard away, so the ball does it directly.
            Image(systemName: "keyboard.chevron.compact.down")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white)
        } else {
            ZStack {
                Circle().fill(.white.opacity(0.18)).frame(width: 40, height: 40)
                Circle().fill(.white.opacity(0.32)).frame(width: 31, height: 31)
                Circle().fill(.white.opacity(0.92)).frame(width: 22, height: 22)
            }
        }
    }

    /// The ball, whose glass stretches into the menu it opens and shrinks back.
    @ViewBuilder
    private func floatingMenu(wide: Bool) -> some View {
        if showsBall {
            FloatingBall(title: keyboard ? "收起键盘" : "设备操作",
                         hint: keyboard ? nil : "打开设备操作菜单。按住拖动可移到其他位置",
                         isOpen: menuOpen,
                         action: ballTapped) {
                ballLabel
            } menu: {
                menuPanel(columns: menuColumns(wide: wide))
            }
            .transition(.opacity)
        }
    }

    private func ballTapped() {
        if keyboard {
            keyboard = false
        } else {
            menuOpen = true
        }
    }

    /// The focused device's actions, opened from the floating ball, which draws their glass.
    private func menuPanel(columns: Int) -> some View {
        let width = CGFloat(columns) * Self.tileWidth + CGFloat(columns - 1) * Self.tileSpacing + 32
        return ViewThatFits(in: .vertical) {
            menuContent(columns: columns)
            ScrollView { menuContent(columns: columns) }
                .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: width)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { menuOpen = false }
    }

    private func menuContent(columns: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(screen?.name ?? "设备画面")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(connection.hostName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if canMinimize || showsSeveral || canAdd {
                workspaceActions
            }
            if grid {
                ScrollView(.horizontal, showsIndicators: false) { deviceChips }
                    .scrollBounceBehavior(.basedOnSize)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.tileWidth), spacing: Self.tileSpacing),
                                     count: columns),
                      alignment: .leading, spacing: 12) {
                menuTiles
            }
        }
        .padding(16)
    }

    /// Where the devices are and which: shrink them into small windows, change the layout, add more.
    private var workspaceActions: some View {
        HStack(spacing: 8) {
            if canMinimize {
                Button { closingMenu(minimize) } label: {
                    BallAction(title: "小窗", symbol: "chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("缩小为小窗")
                .accessibilityHint("设备在小窗中继续显示，可以回到设备列表打开或启动其他设备")
            }
            if showsSeveral {
                Menu {
                    LayoutChoices(current: connection.layoutChoice, choose: chooseLayout)
                } label: {
                    BallAction(title: "布局", symbol: connection.layoutChoice.symbol)
                }
                .accessibilityLabel("布局")
                .accessibilityValue(connection.layoutChoice.title)
                .systemMenuColors()
            }
            if canAdd {
                Button(action: openAddDevices) {
                    BallAction(title: "添加", symbol: "plus")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加设备")
            }
        }
    }

    @ViewBuilder
    private var menuTiles: some View {
        let buttons = capabilities?.buttons ?? []
        ForEach(Self.navigationButtons.filter { buttons.contains($0.name) }, id: \.name) { button in
            menuButton(button.title, symbol: button.symbol) {
                connection.send(.press(button: button.name))
            }
        }
        menuButton("键盘", symbol: "keyboard", label: "显示键盘") {
            if let capabilities, !capabilities.keyboard {
                connection.show(capabilities.keyboardUnavailableReason ?? "这台设备不支持键盘输入")
            } else {
                keyboard = true
            }
        }
        Menu {
            clipboardActions
        } label: {
            MenuTile(title: "剪贴板", symbol: "doc.on.clipboard")
        }
        .accessibilityLabel("剪贴板")
        .systemMenuColors()
        if canPlaySound {
            menuButton(soundPlaying ? "静音" : "声音", symbol: soundPlaying ? "speaker.wave.2.fill" : "speaker.slash",
                       label: soundPlaying ? "关闭设备声音" : "播放设备声音", selected: soundPlaying) {
                connection.toggleAudio()
            }
            .accessibilityHint("设备的声音会在 \(ThisDevice.name) 上播放，设备本身暂时静音")
        }
        menuButton("截图", symbol: "camera", label: "保存设备截图") {
            connection.send(.screenshot)
        }
        if connection.isRecording {
            menuButton("停止录屏", symbol: "stop.fill", tint: .red) { connection.stopRecording() }
        } else {
            menuButton(showsSeveral ? "同框录制" : "录屏", symbol: "record.circle",
                       label: showsSeveral ? "录制全部设备（同框）" : "录制屏幕", action: startRecording)
        }
        if showsPictureInPictureButton {
            menuButton(pictureInPicture.isActive ? "退出画中画" : "画中画",
                       symbol: pictureInPicture.isActive ? "pip.exit" : "pip.enter") {
                keyboard = false
                pictureInPicture.toggle()
            }
            .accessibilityHint(pictureInPicture.isActive ? "回到这里显示设备画面" : "在其他 App 上方显示设备画面")
        }
        if capabilities?.canRotate == true {
            Menu {
                Button("向左旋转", systemImage: "rotate.left") { closingMenu { connection.send(.rotate(.left)) } }
                Button("向右旋转", systemImage: "rotate.right") { closingMenu { connection.send(.rotate(.right)) } }
            } label: {
                MenuTile(title: "旋转", symbol: "rotate.right")
            }
            .accessibilityLabel("旋转")
            .systemMenuColors()
        }
        Menu {
            moreActions
            Section {
                // Closing loses nothing and the device can be reopened, so it is not destructive.
                Button(closeTitle, systemImage: "xmark") {
                    closingMenu(close)
                }
            }
        } label: {
            MenuTile(title: "更多", symbol: "ellipsis")
        }
        .accessibilityLabel("更多设备操作")
        .systemMenuColors()
        menuButton("退出全屏", symbol: "arrow.down.right.and.arrow.up.left") {
            setFullScreen(false)
        }
        .accessibilityHint("回到顶部和底部都有按钮的布局")
    }

    /// Volume, lock and the devices shown at once, which the menus have no room for.
    @ViewBuilder
    private var moreActions: some View {
        if canAdd || showsSeveral {
            Section("同时显示") {
                if canAdd {
                    Button("添加设备…", systemImage: "plus.rectangle.on.rectangle") { closingMenu(openAddDevices) }
                }
                if showsSeveral, let screen {
                    Button("关闭“\(screen.name)”的画面", systemImage: "xmark.rectangle") {
                        closingMenu { connection.stopShowing(screen.deviceID) }
                    }
                    Button("关闭全部设备画面", systemImage: "xmark.square") { closingMenu(closeAll) }
                }
            }
        }
        if supportsMultipleWindows && closeWindow == nil {
            Section {
                Button("在新窗口中打开", systemImage: "macwindow.badge.plus") { closingMenu(moveToWindow) }
            }
        }
        Section {
            ForEach(availableHardwareButtons, id: \.name) { button in
                Button(button.title, systemImage: button.symbol) {
                    closingMenu { connection.send(.press(button: button.name)) }
                }
            }
        }
#if DEBUG
        Section {
            Toggle("显示传输统计", systemImage: "chart.bar", isOn: $showStatistics)
        }
#endif
    }

    /// Full rows where possible: three by three like AssistiveTouch for an iPhone, four across
    /// for Android's extra keys, and two rows in landscape.
    private func menuColumns(wide: Bool) -> Int {
        let buttons = capabilities?.buttons ?? []
        let optional = [canPlaySound, showsPictureInPictureButton, capabilities?.canRotate == true]
        // Keyboard, clipboard, screenshot, recording, more and exit are always there.
        let count = Self.navigationButtons.filter { buttons.contains($0.name) }.count + 6
            + optional.filter { $0 }.count
        if wide { return min(6, max(3, (count + 1) / 2)) }
        return count <= 9 ? 3 : 4
    }

    private var availableHardwareButtons: [(name: String, title: String, symbol: String)] {
        let buttons = capabilities?.buttons ?? []
        return Self.hardwareButtons.filter { buttons.contains($0.name) }
    }

    /// The devices shown at once: tap one to control it, or add and remove devices.
    private var deviceChips: some View {
        HStack(spacing: 8) {
            ForEach(connection.screens) { item in
                DeviceChip(screen: item, focused: item.deviceID == screen?.deviceID,
                           playing: connection.audioDeviceID == item.deviceID,
                           focus: { connection.focus(item.deviceID) },
                           remove: { connection.stopShowing(item.deviceID) })
            }
        }
    }

    /// Text between this iPhone and the device: paste into its focused field, or copy what it copied.
    private var clipboardActions: some View {
        Section("剪贴板") {
            Button("粘贴到设备", systemImage: "doc.on.clipboard") {
                closingMenu {
                    keyboard = false
                    connection.pasteToDevice()
                }
            }
            Button("从设备复制", systemImage: "doc.on.doc") { closingMenu { connection.copyFromDevice() } }
        }
    }

    /// Android 11 and later can send their sound; Macs from before sound was forwarded cannot.
    private var canPlaySound: Bool { connection.canPlayAudio && capabilities?.audio == true }
    private var soundPlaying: Bool { connection.audioDeviceID != nil && connection.audioDeviceID == screen?.deviceID }

    /// Acting on the device closes the menu so the result shows.
    private func closingMenu(_ action: () -> Void) {
        menuOpen = false
        action()
    }

    private func menuButton(_ title: String, symbol: String, label: String? = nil, selected: Bool = false,
                            tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button {
            closingMenu(action)
        } label: {
            MenuTile(title: title, symbol: symbol, selected: selected, tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? title)
    }

    // MARK: Status

    /// First in the header or rail, or over a full-screen status without a picture: shrinks the
    /// devices into small windows over the device list, like a minimized call. A window of its
    /// own closes instead.
    private func leadingButton(onPicture: Bool) -> some View {
        let symbol = canMinimize ? "chevron.down" : "xmark"
        return Button(action: canMinimize ? minimize : close) {
            if onPicture {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .floatingGlass(in: Circle())
                    .frame(width: Self.buttonSize, height: Self.buttonSize)
                    .contentShape(Rectangle())
                    .contentShape(.hoverEffect, Circle().inset(by: 2))
                    .hoverEffect(.highlight)
            } else {
                HeaderIcon(symbol: symbol)
            }
        }
        .accessibilityLabel(canMinimize ? "缩小为小窗" : "关闭窗口")
        .accessibilityHint(canMinimize ? "设备在小窗中继续显示，可以回到设备列表打开或启动其他设备" : "")
    }

    @ViewBuilder
    private var status: some View {
        if case .failed(let message) = connection.state {
            ScreenStatus(title: "远程控制已暂停", detail: message, symbol: "antenna.radiowaves.left.and.right.slash",
                         action: ("重新连接", connection.connect))
        } else if connection.state == .connecting {
            ScreenStatus(title: "正在连接 Mac", detail: connection.hostName)
        } else if let reason = screen?.closedReason {
            ScreenStatus(title: "设备画面已关闭", detail: reason == "设备画面已关闭" ? nil : reason,
                         symbol: "rectangle.slash", action: ("重新打开", { connection.reopen(screen?.deviceID) }))
        } else if screen?.isOpening == true {
            ScreenStatus(title: "正在打开设备画面", detail: screen?.name)
        } else if isOpen, let screen, connection.isDisplayOff(screen.deviceID) {
            // Covers the last picture, which is out of date while the display is off.
            let locked = connection.isLocked(screen.deviceID)
            ScreenStatus(title: "屏幕已关闭", detail: locked ? "设备已锁定" : "设备屏幕亮起后显示画面",
                         symbol: locked ? "lock.fill" : "moon.fill", action: wakeAction(screen))
                .background(Color.black)
        } else if isOpen && !hasPicture {
            FirstFrameStatus(refresh: connection.requestKeyFrame, reopen: { connection.reopen(screen?.deviceID) })
        }
    }

    /// Whether the focused device shows its lock screen, with its display on.
    private var showsLockScreen: Bool {
        guard hasPicture, let screen else { return false }
        return connection.isLocked(screen.deviceID) && !connection.isDisplayOff(screen.deviceID)
    }

    /// Wakes a device whose display is off, on Macs that can.
    private func wakeAction(_ screen: MacConnection.Screen) -> (title: String, run: () -> Void)? {
        guard screen.capabilities?.wake == true else { return nil }
        return ("唤醒屏幕", { connection.wake(screen.deviceID) })
    }

    fileprivate static let buttonSize: CGFloat = 44
    /// What the header, the device bar, a labeled rail and a row of buttons take from the pictures.
    private static let headerHeight = 52.0
    private static let deviceBarHeight: CGFloat = 48
    private static let labeledRailWidth: CGFloat = 76
    private static let railSpace = 88.0
    private static let buttonRowSpace = 70.0
    fileprivate static let tileWidth: CGFloat = 66
    private static let tileSpacing: CGFloat = 8

    private static let navigationButtons = [
        (name: "back", title: "返回", symbol: "chevron.backward"),
        (name: "home", title: "主屏幕", symbol: "circle"),
        (name: "app_switch", title: "最近使用", symbol: "square.on.square"),
    ]
    private static let hardwareButtons = [
        (name: "volume_up", title: "提高音量", symbol: "speaker.wave.3"),
        (name: "volume_down", title: "降低音量", symbol: "speaker.wave.1"),
        (name: "lock", title: "锁定", symbol: "lock"),
    ]
}

/// A part of the remote screen that SwiftUI builds in an update of its own, after the screen's
/// body has returned, the way it builds a `GeometryReader`'s content. Built as one nested view
/// type, the screen with its controls and menus took more stack to create than the 1 MB an
/// iPhone or iPad gives its main thread. Each part keeps its view type to itself; a part keeps
/// its place and its view's type, so what it shows keeps its identity, as the video view must.
private struct ScreenPart: View {
    let content: () -> AnyView

    var body: some View { content() }
}

/// A round icon button's look, in the header.
private struct HeaderIcon: View {
    let symbol: String
    /// Marks a mode that is on.
    var selected = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(selected ? MobileTheme.ink : .white)
            .frame(width: 36, height: 36)
            .background(selected ? MobileTheme.mint : .white.opacity(0.1), in: Circle())
            .frame(width: RemoteScreenView.buttonSize, height: RemoteScreenView.buttonSize)
            .contentShape(Rectangle())
            .contentShape(.hoverEffect, Circle().inset(by: 2))
            .hoverEffect(.highlight)
    }
}

/// A device control's look, in the row of buttons or the rail: an icon, titled unless compact.
private struct ControlLabel: View {
    let title: String
    let symbol: String
    let compact: Bool
    var selected = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 4) {
            // Symbols differ in height; a fixed slot keeps every title on one line.
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .frame(height: 22)
            if !compact && !dynamicTypeSize.isAccessibilitySize {
                Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .foregroundStyle(selected ? MobileTheme.ink : Color.white)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .frame(minHeight: RemoteScreenView.buttonSize)
        .background(selected ? MobileTheme.mint : .clear, in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle())
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 18))
        .hoverEffect(.highlight)
        .accessibilityShowsLargeContentViewer {
            Label(title, systemImage: symbol)
        }
    }
}

/// A layout action's look in the floating ball's menu, a row above the device's actions.
private struct BallAction: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
            Text(title).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 38)
        .background(.white.opacity(0.12), in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Capsule())
        .hoverEffect(.highlight)
    }
}

/// An action's look in the floating ball's menu.
private struct MenuTile: View {
    let title: String
    let symbol: String
    var selected = false
    var tint: Color?

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(selected ? MobileTheme.ink : Color.white)
                .frame(width: 50, height: 50)
                .background(tint ?? (selected ? MobileTheme.mint : .white.opacity(0.12)), in: Circle())
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(width: RemoteScreenView.tileWidth)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
    }
}

/// A shown device in the bar above the pictures or the floating menu: tap to control it, or close it.
private struct DeviceChip: View {
    let screen: MacConnection.Screen
    let focused: Bool
    let playing: Bool
    let focus: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: focus) {
                HStack(spacing: 5) {
                    if playing { Image(systemName: "speaker.wave.2.fill").font(.caption2) }
                    Text(screen.name).font(.footnote.weight(.semibold)).lineLimit(1)
                }
                .padding(.leading, 12)
                .frame(minHeight: 34)
            }
            .accessibilityLabel(screen.name)
            .accessibilityValue(focused ? "正在操控" : "")
            .accessibilityHint(focused ? "" : "操控这台设备")
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 26, height: 34)
                    .padding(.trailing, 4)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭\(screen.name)的画面")
        }
        .buttonStyle(.plain)
        .foregroundStyle(focused ? MobileTheme.ink : Color.white)
        .background(focused ? MobileTheme.mint : .white.opacity(0.12), in: Capsule())
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
        .frame(minHeight: 44)
    }
}

extension View {
    /// SwiftUI draws menu item symbols in the tint. System menus draw them like their titles,
    /// so the mint that marks the controls stays out of their menus.
    func systemMenuColors() -> some View {
        tint(.primary)
    }

    /// The backdrop of controls floating over the device picture. Small regular glass turns
    /// light over a bright screen, so use clear glass over a dimming layer to keep white
    /// symbols legible on any picture.
    @ViewBuilder
    func floatingGlass(in shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            background(.black.opacity(0.45), in: shape)
                .glassEffect(.clear, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
                .overlay { shape.stroke(.white.opacity(0.12), lineWidth: 0.5) }
        }
    }

    /// The floating ball's glass, which becomes its menu's when open. The ball's is clear over
    /// a dimming layer, like `floatingGlass`. The menu's is regular glass darkened by a tint
    /// rather than covered, so its edges still bend the picture and the white labels stay
    /// legible over a bright screen. One modifier for both keeps the glass the same view
    /// while it stretches.
    @ViewBuilder
    func ballGlass(open: Bool, in shape: some Shape) -> some View {
        if #available(iOS 26, *) {
            background(.black.opacity(open ? 0 : 0.45), in: shape)
                .glassEffect(open ? .regular.tint(.black.opacity(0.35)) : .clear, in: shape)
        } else {
            background(open ? .regularMaterial : .ultraThinMaterial, in: shape)
                .overlay { shape.stroke(.white.opacity(0.12), lineWidth: 0.5) }
        }
    }
}

/// A quiet screen may send just one key frame before the view is ready. Request a fresh
/// one only while waiting for the first decoded picture; a still picture needs no traffic.
private struct FirstFrameStatus: View {
    let refresh: () -> Void
    let reopen: () -> Void
    @State private var delayed = false

    var body: some View {
        ScreenStatus(
            title: delayed ? "暂未收到画面" : "正在接收画面",
            detail: delayed ? "请检查 Mac 上的设备是否仍在显示画面。" : nil,
            symbol: delayed ? "display" : nil,
            action: delayed ? ("重新打开", reopen) : nil
        )
        .task {
            do {
                try await Task.sleep(for: .milliseconds(700))
                refresh()
                try await Task.sleep(for: .seconds(5))
                delayed = true
            } catch {
                // The picture arrived or the session ended.
            }
        }
    }
}

private struct ScreenStatus: View {
    let title: String
    var detail: String?
    var symbol: String?
    var action: (title: String, run: () -> Void)?

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var content: some View {
        VStack(spacing: 12) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.title2)
                } else {
                    ProgressView().tint(MobileTheme.accent)
                }
            }
            .foregroundStyle(MobileTheme.accent)
            .frame(width: 54, height: 54)
            .background(MobileTheme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityHidden(true)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let detail, !detail.isEmpty {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            if let action {
                Button(action.title, action: action.run)
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(MobileTheme.ink)
                    .controlSize(.large)
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(maxWidth: 420)
    }
}

/// Shows a recording is running and how long; tapping it stops and saves the recording.
struct RecordingIndicator: View {
    let startedAt: Date
    let stop: () -> Void

    var body: some View {
        Button(action: stop) {
            HStack(spacing: 7) {
                Circle()
                    .fill(.red)
                    .frame(width: 9, height: 9)
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    Text(Duration.seconds(max(0, context.date.timeIntervalSince(startedAt).rounded(.down))),
                         format: .time(pattern: .minuteSecond))
                        .monospacedDigit()
                }
                Image(systemName: "stop.fill")
                    .font(.caption2)
                    .padding(.leading, 2)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(.black.opacity(0.68), in: Capsule())
            .overlay(Capsule().strokeBorder(.red.opacity(0.7), lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("正在录屏")
        .accessibilityHint("轻点停止并存入照片")
    }
}

#if DEBUG
private struct DebugStatsHUD: View {
    @ObservedObject var store: DebugStreamStatsStore
    let overUSB: Bool
    private var stats: DebugStreamStats { store.current }

    private var latencyColor: Color {
        guard let ms = stats.latencyMs else { return .secondary }
        if ms < 25 { return .green }
        if ms < 60 { return .yellow }
        return .red
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(String(format: "%.0f fps", stats.fps))
                    .foregroundStyle(.white)
                Text("·").foregroundStyle(.secondary)
                if let latency = stats.latencyMs {
                    Text(String(format: "延迟 %.1f ms", latency))
                        .foregroundStyle(latencyColor)
                } else {
                    Text("延迟 --")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))

            HStack(spacing: 5) {
                Text(overUSB ? "USB" : "网络")
                if let rtt = stats.rttMs {
                    Text(String(format: "RTT %.1fms", rtt))
                }
                if let enc = stats.encodeMs {
                    Text(String(format: "编码 %.1fms", enc))
                }
                if stats.bitrateMbps > 0.05 {
                    Text(String(format: "%.1fMbps", stats.bitrateMbps))
                }
            }
            .font(.system(size: 9.5, weight: .regular, design: .monospaced))
            .foregroundStyle(.white.opacity(0.75))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
#endif
