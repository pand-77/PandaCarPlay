import UIKit
import ObjectiveC
import SwiftUI
import AVKit
import Network
import NetworkExtension
import SystemConfiguration.CaptiveNetwork
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let sameDevice = SameDeviceProbe()
    private let nameField = UITextField()
    private let pandaAddressField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int {
        // 保留旧版本的持久化原始值，避免已有偏好失效。
        case phone = 1, carBluetooth = 3

        var title: String {
            switch self {
            case .phone: return CWL("由 iPhone 输出")
            case .carBluetooth: return CWL("车机蓝牙")
            }
        }

        var explanation: String {
            switch self {
            case .phone: return CWL("声音留在 iPhone，例如手机扬声器或蓝牙耳机。")
            case .carBluetooth: return CWL("声音经蓝牙（A2DP）送到车机音响。先在系统设置里把车机蓝牙配对好。")
            }
        }
    }
    private var pandaSoundOutput: SoundOutput {
        get {
            let saved = (UserDefaults.standard.object(forKey: "pandaSoundOutput") as? Int)
                .flatMap(SoundOutput.init(rawValue:))
            return saved == .phone ? .phone : .carBluetooth
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "pandaSoundOutput") }
    }
    private var soundOutput: SoundOutput {
        // 画面走亿连链路；声音两条路可选：车机蓝牙（A2DP）或 iPhone 自带。
        return pandaSoundOutput
    }
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    /// 「读取当前 Wi-Fi」正在等定位授权，授权回来后要继续读。
    private var awaitingReadResult = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { $0.title })
    /// 「检测到车机热点就自动连接」总开关。默认关：之前默认开，人还在输密码就被它抢去起流了。
    private let hotspotAutoStartSwitch = UISwitch()
    /// 上一次「画面断联→重启 CarPlay」的时间，用来避免连续重启把车机打得更乱。
    private var lastRestartCarPlayAt = Date.distantPast
    /// 主线程侧的总开关副本（默认关）。
    private var hotspotAutoStartEnabled = false
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    private static let wallpaperPairingKey = "pandaWallpaperPairingKey.v2"
    private var wallpaperSelectedKey: String?
    private var wallpaperSnapshot: CarPlayWallpaperService.Snapshot?
    private var wallpaperLoading = false
    private var importingWallpaper = false
    private var manualStopToken = UUID()
    private var pendingWallpaperMode: CarPlayWallpaperService.Mode?
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    /// Automatic restarts for lighter settings in this connection; at most two.
    private var autoRestarts = 0
    /// 倒车断画面触发 CarPlay 重启的冷却时间，挪车反复挂挡时不要连着重启。
    private var lastPandaStallRestart = Date.distantPast
    private var stallRestartWindowStart = Date.distantPast
    private var stallRestartCount = 0
    private var autoRestartAttempt = 0
    private var autoRestartBgTask: UIBackgroundTaskIdentifier = .invalid
    private var restartHeartbeat: DispatchSourceTimer?
    private var heartbeatTick = 0
    /// 0 = normal, 1 = 30 FPS, 2 = also at most 720p. Raised by 自动重启 when the stream keeps hitching.
    private var lightLevel = 0
    private var restartingAutomatically = false
    private var sessionWatchdog: Timer?
    /// 主页「WiFi 连接」那行要显示当前手机的 Wi-Fi 名称
    private var homeWiFiName: String?
    /// 主页「WiFi 连接」整行：点一下就能在 App 里换网络
    private var wifiNameTimer: Timer?
    private var pendingRestartReason: String?
    /// 意外断连（接收端报错等）后要自动把 CarPlay 拉回来，手动点停止不算
    private var wantsAutoRecovery = false
    /// 最近一次收到车机/源头动静的时刻，用来判断「进程活着但会话已经死了」。
    private var lastSessionActivityAt = Date()
    /// 锁屏时重建失败后的重试计数（每 15 秒一次，最多 8 次），回前台清零。
    private var lockedRetryCount = 0
    private var lockedRetryWork: DispatchWorkItem?
    private var recoveryAttempts = 0
    private var lastRecoveryAttemptAt: Date = .distantPast
    /// 用户自己点了停止：只有这种情况才不再自动连回去。
    private var userStopped = false
    /// 上一次真正启动成功用的本机地址。锁屏重建时 Wi-Fi 地址会短暂读不到，
    /// 用它顶上，别让重建卡在「等 Wi-Fi 分配地址」。
    private var lastKnownCarAddress: String?
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    /// CarPlay keys under the inline video.
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    private var needsNetworkDetails: Bool { true }
    private let startButton = UIButton(type: .system)
    private weak var previewCardView: UIView?
    private var stackLeading: NSLayoutConstraint?
    private var stackTrailing: NSLayoutConstraint?
    private weak var metricsRowView: UIStackView?
    private weak var runStatusBarView: UIView?
    private weak var heroCardView: UIStackView?
    private weak var bottomBarView: UIStackView?
    private weak var launchStack: UIStackView?
    private var compactStartWidth: NSLayoutConstraint?
    private let videoActions = UIStackView()
    /// CarPlay keys under the inline video.
    private let controlBar = UIStackView()
    private var metricValueLabels: [UILabel] = []
    private let heading = UILabel()
    // 「车机互联」配色：深色沿用参考图的深蓝 + 青色，浅色换成浅灰白底 + 蓝色强调。
    // 配色全部跟着主题走：樱花粉 / 竹叶青（App 已强制浅色，不再分深浅色两套）
    /// 连上了的那颗点：绿＝已连接，灰＝还没连。
    static let connectedDot = UIColor(red: 0.196, green: 0.784, blue: 0.443, alpha: 1)
    static let pandaBrandBlue = UIColor(red: 0.10, green: 0.42, blue: 0.96, alpha: 1)
    private weak var homeRunStatusLabel: UILabel?
    static let idleDot = UIColor(red: 0.227, green: 0.165, blue: 0.180, alpha: 0.28)
    private let statusLabel = UILabel()
    private let startupHint = UILabel()
    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let logView = UITextView()
    private let videoSurface = H264Surface()
    private weak var homeStatusDot: UIImageView?
    private var negotiatedCarSize: (width: Int, height: Int)?
    private var carResolutionText: String {
        if let size = negotiatedCarSize { return "\(size.width)×\(size.height)" }
        return "1024×496"
    }
    private let startCaption = UILabel()
    private let inlineVideoContainer = UIView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private var pipRecoveryWork: DispatchWorkItem?
    private var pipRecoveryAttempts = 0
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
    private enum HeadUnitOutput {
        case panda
        var title: String { CWL("熊猫车机") }
    }
    private let outputMode: HeadUnitOutput = .panda
    private var pandaHeadUnitConnected = false
    private func updatePandaStatus(_ message: String) {
        // 车机报「仪表已连接」「正在投屏」才算真的连上；报失败就退回未连接。
        if message.contains("正在投屏") || message.contains("仪表已连接") {
            pandaHeadUnitConnected = true
        } else if message.contains("失败") || message.contains("未连接") {
            pandaHeadUnitConnected = false
        }
        refreshHomeStatus()
    }

    private func detachVideoSurface() {
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        NSLayoutConstraint.deactivate(homePreviewConstraints)
        inlineVideoConstraints = []
        homePreviewConstraints = []
        videoSurface.removeFromSuperview()
    }

    private func restoreVideoSurface() {
        restoreInlineVideoSurface()
    }

    private func bitrateLabelText() -> String {
        String(format: "%.1f Mbps", Double(CfmotoProfile.sixInch.bitrate) / 1_000_000)
    }

    private func refreshMetricValues() {
        guard metricValueLabels.count == 3 else { return }
        let plan = running ? (liveDisplay ?? planDisplay()) : planDisplay()
        metricValueLabels[0].text = "\(plan.width)×\(plan.height)"
        metricValueLabels[1].text = "\(plan.fps) FPS"
        metricValueLabels[2].text = bitrateLabelText()
    }

    private func updateCapLabel() {
        if running {
            startCaption.text = keepAliveSwitch.isOn ? CWL("锁屏后继续运行已开启") : CWL("锁屏后继续运行未开启")
        } else if waitingForNetwork {
            startCaption.text = CWL("正在等待 Wi-Fi 分配 IP 地址…")
        } else {
            let ssid = WiFiPresetStore.selected()?.ssid
                ?? ((ssidField.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty ? nil : ssidField.text)
            startCaption.text = ssid.map { CWL("等待启动 · {1} · 自动查找车机 IP", [$0]) }
                ?? CWL("等待启动 · 自动查找车机 IP")
        }
    }

    /// 参照 1.5：未连接 = 熊猫卡片 + 启动按钮；连接后切成预览 + 数据 + 状态条 + 停止。
    private func applyLayoutMode(animated: Bool = false) {
        if animated { view.layoutIfNeeded() }
        let live = running
        let waiting = !live && waitingForNetwork
        navigationController?.navigationBar.prefersLargeTitles = live
        navigationItem.largeTitleDisplayMode = live ? .always : .never
        compactStartWidth?.isActive = live
        launchStack?.alignment = live ? .center : .fill
        if !live { startupHintTask?.cancel() }
        stackLeading?.constant = live ? 16 : 24
        stackTrailing?.constant = live ? -16 : -24
        if let launch = launchStack, let host = launch.superview as? UIStackView {
            let isLast = host.arrangedSubviews.last === launch
            let index = host.arrangedSubviews.firstIndex(of: launch) ?? -1
            if live, !isLast {
                host.removeArrangedSubview(launch)
                host.addArrangedSubview(launch)
            } else if !live, index != 1 {
                host.removeArrangedSubview(launch)
                host.insertArrangedSubview(launch, at: min(1, host.arrangedSubviews.count))
            }
        }
        previewCardView?.isHidden = !live
        if live { inlineVideoContainer.isHidden = false }
        metricsRowView?.isHidden = !live
        runStatusBarView?.isHidden = !live
        heroCardView?.isHidden = live
        bottomBarView?.isHidden = live
        videoActions.isHidden = !live
        controlBar.isHidden = !live
        var config: UIButton.Configuration = live ? .bordered() : .filled()
        if live {
            config.background.backgroundColor = .systemBackground
            config.background.strokeColor = .systemRed
            config.background.strokeWidth = 1.5
            config.baseForegroundColor = .systemRed
            config.title = CWL("停止投屏")
            config.image = UIImage(systemName: "stop.fill")
        } else if waiting {
            config.baseBackgroundColor = Self.pandaBrandBlue
            config.baseForegroundColor = .white
            config.title = CWL("取消连接")
            config.image = UIImage(systemName: "xmark")
        } else {
            config.baseBackgroundColor = Self.pandaBrandBlue
            config.baseForegroundColor = .white
            config.title = CWL("启动 CarPlay")
            config.image = UIImage(systemName: "play.fill")
        }
        config.cornerStyle = .capsule
        config.imagePadding = 8
        config.contentInsets = NSDirectionalEdgeInsets(top: 20, leading: 24, bottom: 20, trailing: 24)
        startButton.configuration = config
        startButton.setTitle(config.title, for: .normal)
        updateCapLabel()
        refreshMetricValues()
        if animated, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.view.layoutIfNeeded()
            }
        } else {
            view.layoutIfNeeded()
        }
    }

    /// 主页状态文字：1.5 的状态胶囊 + 运行态状态条。
    private func refreshHomeStatus() {
        let connected = running && (pandaHeadUnitConnected || displayedVideo)
        if let runLabel = homeRunStatusLabel {
            runLabel.text = connected ? CWL("已连接熊猫车机 · 投屏中") : CWL("车机连接中 · 正在等待画面…")
        }
        if running {
            statusLabel.text = connected ? CWL("正在显示 CarPlay") : CWL("正在连接 CarPlay…")
        } else {
            statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("未连接")
        }
        homeStatusDot?.tintColor = Self.pandaBrandBlue
        if running, !displayedVideo { videoSurface.primeWithPlaceholder(pipPlaceholderImage) }
        refreshMetricValues()
    }

    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint?
    /// 首页车图上的实时画面容器：连上 CarPlay 后把 videoSurface 搬进来。
    /// 首页小窗固定按车机协商的 1024×496 摆，不跟解码尺寸跳。
    private var homePreviewConstraints: [NSLayoutConstraint] = []
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    private var identity: AccessoryIdentity?
    private var running = false
    /// 起流时拿到的运行时凭证，逐帧校验用；不是布尔开关，伪造需要会话密钥 + 设备标识。
    /// 运行中车机蓝牙是否已从音频路由里消失（用于去重日志）。
    private var lines: [String] = []
    /// 断链/崩溃/失败这类关键行不参与环形淘汰，永远留在导出里。
    private var keyLines: [String] = []
    private var lastLogAt: TimeInterval = 0
    private var sessionStartedAt: Date?
    private var didAutoLaunch = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 「打开 App 就自动开投」已按需求关闭：进软件不再自动启动 CarPlay，
        // 必须手动点「启动 CarPlay」，或从桌面/锁屏小组件、控制中心点「开始连接」。
        didAutoLaunch = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    /// 把「车机协商尺寸」刷新到首页指标和设置页（未协商前显示默认 1024×496）。
    private func refreshCarSizeLabels() {
        refreshMetricValues()
        if settingsNavigation?.view.window != nil { reloadVisibleSettings() }
    }

    /// 每 2 秒看一眼：CarPlay 模式下标了「该自动恢复」但会话没在跑，就立刻拉起来。
    /// 用来兜住 onFailure 根本没回调的情况（进程被挂起、系统直接掐链路）。
    @objc private func checkSessionRecovery() {
        // 每 2 秒顺带纠一次状态栏：画中画确实在跑、但状态还挂着「画中画未开启」时刷回正常文案。
        if running, pictureInPicture.isActive,
           statusLabel.text == CWL("画中画未开启，可点「画中画」重试") {
            refreshHomeStatus()
        }
        // 人在输密码/开着设置页时不许后台动作：一收键盘就没法把预设填完。
        guard !isTypingInField, presentedViewController == nil else { return }
        guard running == false, wantsAutoRecovery, !userStopped, !restartingAutomatically else { return }
        guard autoRestartAttempt == 0 else { return }
        startRecovery(reason: CWL("会话看门狗：CarPlay 没在跑"))
    }

    /// 读当前手机连着的 Wi-Fi 名称。iOS 只有两条路：NEHotspotNetwork（要定位权限）
    /// 和老接口 CNCopyCurrentNetworkInfo（要「访问 Wi-Fi 信息」授权）。两条都试一遍，
    /// 都拿不到就留空显示「已连接」——绝不拿存着的车机热点名顶替，那样会显示成错的网。
    private func refreshHomeWiFiName() {
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
            return
        }
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                if let ssid = network?.ssid, !ssid.isEmpty {
                    self.applyHomeWiFiName(ssid, source: "NEHotspotNetwork")
                } else {
                    self.applyHomeWiFiName(self.legacyWiFiSSID(), source: "CNCopy")
                }
            }
        }
    }

    /// 老接口兜底：有些签名带「访问 Wi-Fi 信息」但 NEHotspotNetwork 不给结果。
    private func legacyWiFiSSID() -> String? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String] else { return nil }
        for name in interfaces {
            guard let info = CNCopyCurrentNetworkInfo(name as CFString) as? [String: Any],
                  let ssid = info[kCNNetworkInfoKeySSID as String] as? String, !ssid.isEmpty else { continue }
            return ssid
        }
        return nil
    }

    private func applyHomeWiFiName(_ name: String?, source: String) {
        guard name != homeWiFiName else { return }
        homeWiFiName = name
        log(name.map { "当前 Wi-Fi：\($0)（\(source)）" }
            ?? "读不到当前 Wi-Fi 名称（多半是没给定位权限，或签名没带「访问 Wi-Fi 信息」）")
    }

    // MARK: - 主页直接切 Wi-Fi

    @objc private func openWiFiSwitcher() {
        view.endEditing(true)
        WiFiSwitcher.shared.currentSSID { [weak self] current in
            DispatchQueue.main.async { self?.showWiFiSwitcher(current: current) }
        }
    }

    /// 手机系统已经连上车机热点（GEELY 开头）时，App 不需要再要 Wi-Fi 密码。
    /// 那个密码只在「App 要自己去连/自建网络」时才用；系统已经连上，再逼用户填一遍
    /// 只会让自动连接一直卡在"请输入 Wi-Fi 密码"上反复空转。
    private func currentWiFiName() -> String? {
        if let name = legacyWiFiSSID(), !name.isEmpty { return name }
        return WiFiPresetStore.ssidMatchingCurrentSubnet()
    }

    private var joinedCarHotspot: Bool {
        let target = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, let name = currentWiFiName(), !name.isEmpty else { return false }
        return name == target
    }

    /// 启动前确认当前连着的是车机热点（GEELY 开头）。
    /// 读不到网络名（签名没有 Wi-Fi 信息权限）时按放行处理，否则整台手机都用不了。
    private func guardCarHotspot(_ proceed: @escaping () -> Void) {
        // 已放开 GEELY 热点限制：车机热点、家 Wi-Fi、手机热点均可直接启动
        proceed()
    }

    private func showWiFiSwitcher(current: String?) {
        // 只列设置里存好的 Wi-Fi 预设，点一下就换，别的入口一律不给。
        let presets = WiFiPresetStore.presets()
        let selectedSSID = WiFiPresetStore.selected()?.ssid
        let liveName = (current?.isEmpty == false) ? current : nil
        let choices = presets.map { preset -> WiFiSwitcherSheet.Choice in
            let isCurrent: Bool
            if let liveName {
                isCurrent = preset.ssid == liveName
            } else {
                isCurrent = preset.ssid == selectedSSID
            }
            return WiFiSwitcherSheet.Choice(ssid: preset.ssid, isCurrent: isCurrent)
        }
        let sheet = WiFiSwitcherSheet()
        sheet.choices = choices
        sheet.hint = choices.isEmpty ? CWL("还没有预设网络，先在下面的「管理 Wi-Fi 预设…」里加一个。") : nil
        sheet.onPick = { [weak self] ssid in
            self?.switchWiFi(to: ssid, password: nil)
        }
        sheet.onManage = { [weak self] in
            guard let self else { return }
            self.revealSettings()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.settingsNavigation?.pushViewController(self.presetsPage(), animated: true)
            }
        }
        sheet.modalPresentationStyle = .overFullScreen
        (settingsNavigation ?? self).present(sheet, animated: false)
    }

    /// 切网络：签名允许就直接让系统切换，全程留在 App 内。
    private func switchWiFi(to ssid: String, password: String?) {
        let name = ssid.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let stored = password ?? ((try? WiFiCredentials.password(for: name)) ?? nil)
        statusLabel.text = CWL("正在切换到 {1}…", [name])
        WiFiSwitcher.shared.join(ssid: name, password: stored) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .joined, .alreadyJoined:
                WiFiSwitcher.shared.remember(ssid: name)
                if let stored, !stored.isEmpty { try? WiFiCredentials.save(stored, for: name) }
                // 切换成功后必须同步到首页/设置页正在使用的表单字段，否则点启动仍拿旧 SSID/密码校验。
                if let preset = WiFiPresetStore.presets().first(where: { $0.ssid == name }) {
                    self.applyWiFiPreset(preset)
                } else {
                    self.ssidField.text = name
                    self.passwordField.text = ""
                    self.passwordLoadedForSSID = nil
                    self.loadWiFiPassword()
                    self.refreshNetworkSummary()
                }
                self.updateCapLabel()
                self.log(CWL("已在 App 内切到 Wi-Fi：{1}", [name]))
                self.statusLabel.text = CWL("已切到 {1}", [name])
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.refreshHomeWiFiName()
                    self?.refreshNetworkAddresses()
                }
            case .needsSystemSettings(let reason):
                // 不给「跳系统设置」的入口：这个签名就是切不了，如实告知并把名字复制好。
                self.log(CWL("App 内切 Wi-Fi 失败：{1}", [reason]))
                self.statusLabel.text = CWL("未能切换到 {1}", [name])
                UIPasteboard.general.string = name
                let alert = UIAlertController(title: CWL("没能切换 Wi-Fi"),
                                              message: CWL("当前签名不允许 App 直接改 Wi-Fi（需要「热点配置」能力）。网络名已复制到剪贴板。"),
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: CWL("好"), style: .cancel))
                (self.settingsNavigation ?? self).present(alert, animated: true)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("熊猫")
        navigationController?.navigationBar.prefersLargeTitles = true
        navigationItem.largeTitleDisplayMode = .always
        navigationController?.navigationBar.titleTextAttributes = [.font: UIFont.systemFont(ofSize: 19, weight: .semibold)]
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "gearshape.fill"), style: .plain, target: self, action: #selector(toggleSettings))
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("设置")
        locationManager.delegate = self
        heading.font = .systemFont(ofSize: 26, weight: .bold)
        heading.numberOfLines = 1
        heading.adjustsFontSizeToFitWidth = true
        heading.minimumScaleFactor = 0.7
        statusLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        statusLabel.numberOfLines = 1
        statusLabel.textColor = Self.pandaBrandBlue
        startupHint.font = .systemFont(ofSize: 12.5)
        startupHint.textColor = .secondaryLabel
        startupHint.numberOfLines = 0
        startupHint.adjustsFontForContentSizeCategory = true
        startupHint.isHidden = true
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays", "CarWithin", "guodutongxun", "熊猫", "Panda"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "panda" : $0 } ?? "panda"
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? 36)))
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 36，一般无需修改")
        configureSettingsControls()
        applyAppearance()

        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground
        logView.textColor = .label
        logView.layer.cornerRadius = 12
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true

        // ===== 1.5 首页布局 =====
        let heroIcon = UIImageView(image: UIImage(systemName: "car.fill"))
        heroIcon.tintColor = Self.pandaBrandBlue
        heroIcon.contentMode = .scaleAspectFit
        heroIcon.translatesAutoresizingMaskIntoConstraints = false
        let heroBadge = UIView()
        heroBadge.backgroundColor = .clear
        heroBadge.addSubview(heroIcon)
        NSLayoutConstraint.activate([
            heroIcon.centerXAnchor.constraint(equalTo: heroBadge.centerXAnchor),
            heroIcon.centerYAnchor.constraint(equalTo: heroBadge.centerYAnchor),
            heroIcon.widthAnchor.constraint(equalToConstant: 88),
            heroIcon.heightAnchor.constraint(equalToConstant: 88),
            heroBadge.widthAnchor.constraint(equalToConstant: 96),
            heroBadge.heightAnchor.constraint(equalToConstant: 96)
        ])
        let statusIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        statusIcon.tintColor = Self.pandaBrandBlue
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.widthAnchor.constraint(equalToConstant: 7).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 7).isActive = true
        homeStatusDot = statusIcon
        let statusRow = UIStackView(arrangedSubviews: [statusIcon, statusLabel])
        statusRow.axis = .horizontal; statusRow.alignment = .center; statusRow.spacing = 8
        statusRow.isLayoutMarginsRelativeArrangement = true
        statusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 7, leading: 11, bottom: 7, trailing: 11)
        statusRow.backgroundColor = Self.pandaBrandBlue.withAlphaComponent(0.12)
        statusRow.layer.cornerRadius = 12; statusRow.layer.cornerCurve = .continuous
        statusRow.setContentHuggingPriority(.required, for: .horizontal)
        let copyLabel = UILabel()
        copyLabel.text = CWL("小巧灵动，出行更轻松\n让每一段旅程，都有熊猫的陪伴")
        copyLabel.numberOfLines = 0
        copyLabel.font = .systemFont(ofSize: 14)
        copyLabel.textColor = .secondaryLabel
        let titleSide = UIStackView(arrangedSubviews: [heading, statusRow])
        titleSide.axis = .vertical; titleSide.alignment = .leading; titleSide.spacing = 8
        let titleStack = UIStackView(arrangedSubviews: [heroBadge, titleSide])
        titleStack.axis = .horizontal; titleStack.alignment = .center; titleStack.spacing = 14
        let heroStack = UIStackView(arrangedSubviews: [titleStack, copyLabel])
        heroStack.axis = .vertical; heroStack.spacing = 10
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18)
        heroStack.backgroundColor = .secondarySystemGroupedBackground
        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous
        heroStack.layer.shadowColor = UIColor.black.cgColor
        heroStack.layer.shadowOpacity = 0.06
        heroStack.layer.shadowRadius = 18
        heroStack.layer.shadowOffset = CGSize(width: 0, height: 8)
        heroCardView = heroStack

        var startConfig = UIButton.Configuration.filled()
        startConfig.cornerStyle = .capsule
        startConfig.image = UIImage(systemName: "play.fill")
        startConfig.imagePadding = 8
        startConfig.baseBackgroundColor = Self.pandaBrandBlue
        startConfig.baseForegroundColor = .white
        startConfig.contentInsets = NSDirectionalEdgeInsets(top: 20, leading: 24, bottom: 20, trailing: 24)
        startButton.configuration = startConfig
        startButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 58).isActive = true
        startButton.addTarget(self, action: #selector(toggleReceiver), for: .touchUpInside)
        startCaption.font = .systemFont(ofSize: 12.5); startCaption.textColor = .secondaryLabel; startCaption.textAlignment = .center
        startCaption.numberOfLines = 0
        let launch = UIStackView(arrangedSubviews: [startButton, startCaption])
        launch.axis = .vertical; launch.spacing = 10
        launchStack = launch

        var soundConfig = UIButton.Configuration.plain()
        soundConfig.title = CWL("声音：") + audioRouteDescription
        soundConfig.image = UIImage(systemName: "speaker.wave.2.fill")
        soundConfig.imagePadding = 6
        soundConfig.baseForegroundColor = .secondaryLabel
        soundConfig.contentInsets = .zero
        soundConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming; out.font = UIFont.systemFont(ofSize: 13); return out
        }
        let soundButton = UIButton(configuration: soundConfig)
        soundButton.contentHorizontalAlignment = .leading
        soundButton.addAction(UIAction { [weak self] _ in self?.revealSettings() }, for: .touchUpInside)

        var logConfig = UIButton.Configuration.gray()
        logConfig.title = CWL("日志")
        logConfig.cornerStyle = .capsule
        logConfig.baseForegroundColor = .secondaryLabel
        logConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        logConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming; out.font = UIFont.systemFont(ofSize: 13); return out
        }
        let logButton = UIButton(configuration: logConfig)
        logButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.revealSettings()
            self.settingsNavigation?.pushViewController(self.logPage(), animated: true)
        }, for: .touchUpInside)

        let bottomBar = UIStackView(arrangedSubviews: [soundButton, UIView(), logButton])
        bottomBar.axis = .horizontal; bottomBar.alignment = .center; bottomBar.spacing = 8
        bottomBar.isLayoutMarginsRelativeArrangement = true
        bottomBar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
        bottomBarView = bottomBar

        let previewCard = UIView()
        previewCard.backgroundColor = .clear
        inlineVideoContainer.backgroundColor = .black
        // 画面层容器不能裁剪：AVSampleBufferDisplayLayer 放进 clipsToBounds + cornerRadius 的容器里在 iOS 16 上会整层不渲染。
        inlineVideoContainer.layer.cornerRadius = 0
        inlineVideoContainer.layer.borderWidth = 1
        inlineVideoContainer.layer.borderColor = UIColor(white: 0.5, alpha: 0.35).cgColor
        inlineVideoContainer.clipsToBounds = false
        inlineVideoContainer.isUserInteractionEnabled = true
        inlineVideoContainer.translatesAutoresizingMaskIntoConstraints = false
        previewCard.addSubview(inlineVideoContainer)
        NSLayoutConstraint.activate([
            inlineVideoContainer.topAnchor.constraint(equalTo: previewCard.topAnchor),
            inlineVideoContainer.leadingAnchor.constraint(equalTo: previewCard.leadingAnchor),
            inlineVideoContainer.trailingAnchor.constraint(equalTo: previewCard.trailingAnchor),
            inlineVideoContainer.bottomAnchor.constraint(equalTo: previewCard.bottomAnchor)
        ])
        previewCardView = previewCard

        videoActions.axis = .horizontal; videoActions.distribution = .fill; videoActions.spacing = 10
        var fullscreenConfig = UIButton.Configuration.filled()
        fullscreenConfig.title = CWL("全屏显示")
        fullscreenConfig.image = UIImage(systemName: "arrow.up.left.and.arrow.down.right")
        fullscreenConfig.imagePadding = 9
        fullscreenConfig.baseBackgroundColor = Self.pandaBrandBlue
        fullscreenConfig.baseForegroundColor = .white
        fullscreenConfig.cornerStyle = .fixed
        fullscreenConfig.background.cornerRadius = 14
        fullscreenConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        fullscreenConfig.contentInsets = NSDirectionalEdgeInsets(top: 15, leading: 20, bottom: 15, trailing: 20)
        fullscreenConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming; out.font = UIFont.systemFont(ofSize: 16, weight: .semibold); return out
        }
        fullscreenButton.configuration = fullscreenConfig
        fullscreenButton.layer.cornerRadius = 14
        fullscreenButton.layer.cornerCurve = .continuous
        fullscreenButton.layer.shadowColor = Self.pandaBrandBlue.cgColor
        fullscreenButton.layer.shadowOpacity = 0.22
        fullscreenButton.layer.shadowRadius = 8
        fullscreenButton.layer.shadowOffset = CGSize(width: 0, height: 4)
        fullscreenButton.addTarget(self, action: #selector(showFullscreen), for: .touchUpInside)
        videoActions.addArrangedSubview(fullscreenButton)
        videoActions.isHidden = true
        Self.barControls.forEach { controlBar.addArrangedSubview(makeControlButton($0)) }
        controlBar.axis = .horizontal; controlBar.distribution = .equalSpacing; controlBar.spacing = 0
        controlBar.isHidden = true

        let metricTitles = [CWL("分辨率"), CWL("帧率"), CWL("码率")]
        let metricTiles = metricTitles.enumerated().map { index, title -> UIView in
            let name = UILabel(); name.text = title
            name.font = .systemFont(ofSize: 12); name.textColor = .secondaryLabel
            let value = UILabel()
            value.text = ["\(carResolutionText)", "30 FPS", bitrateLabelText()][index]
            value.font = .systemFont(ofSize: 20, weight: .semibold); value.textColor = .label
            value.adjustsFontSizeToFitWidth = true; value.minimumScaleFactor = 0.55
            if metricValueLabels.count == index { metricValueLabels.append(value) }
            let tile = UIStackView(arrangedSubviews: [name, value])
            tile.axis = .vertical; tile.spacing = 4; tile.alignment = .leading
            tile.isLayoutMarginsRelativeArrangement = true
            tile.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
            tile.backgroundColor = UIColor { trait in
                trait.userInterfaceStyle == .dark ? .tertiarySystemGroupedBackground : UIColor(white: 0.965, alpha: 1)
            }
            tile.layer.cornerRadius = 16; tile.layer.cornerCurve = .continuous
            return tile
        }
        let metricsRow = UIStackView(arrangedSubviews: metricTiles)
        metricsRow.axis = .horizontal; metricsRow.distribution = .fillEqually; metricsRow.spacing = 10
        metricsRowView = metricsRow

        let runStatusBar = UIView()
        runStatusBar.backgroundColor = Self.pandaBrandBlue.withAlphaComponent(0.10)
        runStatusBar.layer.cornerRadius = 12; runStatusBar.layer.cornerCurve = .continuous
        let barDot = UIView(); barDot.backgroundColor = Self.pandaBrandBlue
        barDot.layer.cornerRadius = 4; barDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            barDot.widthAnchor.constraint(equalToConstant: 8),
            barDot.heightAnchor.constraint(equalToConstant: 8)
        ])
        let barLabel = UILabel()
        barLabel.text = CWL("已连接熊猫车机 · 投屏中")
        barLabel.font = .systemFont(ofSize: 13, weight: .medium)
        barLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        barLabel.textColor = Self.pandaBrandBlue
        homeRunStatusLabel = barLabel
        let barRow = UIStackView(arrangedSubviews: [barDot, barLabel])
        barRow.axis = .horizontal; barRow.alignment = .center; barRow.spacing = 8
        barRow.translatesAutoresizingMaskIntoConstraints = false
        runStatusBar.addSubview(barRow)
        NSLayoutConstraint.activate([
            barRow.topAnchor.constraint(equalTo: runStatusBar.topAnchor, constant: 11),
            barRow.bottomAnchor.constraint(equalTo: runStatusBar.bottomAnchor, constant: -11),
            barRow.centerXAnchor.constraint(equalTo: runStatusBar.centerXAnchor)
        ])
        runStatusBarView = runStatusBar

        let stack = UIStackView(arrangedSubviews: [heroStack, launch, bottomBar, previewCard, videoActions, controlBar, metricsRow, runStatusBar, startupHint])
        stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        let compact = startButton.widthAnchor.constraint(equalTo: stack.widthAnchor, multiplier: 0.56)
        compact.priority = UILayoutPriority(999)
        compact.isActive = false
        compactStartWidth = compact
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        view.addSubview(scroll); scroll.addSubview(stack)
        let sLeading = stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 24)
        let sTrailing = stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -24)
        stackLeading = sLeading; stackTrailing = sTrailing
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            sLeading, sTrailing
        ])

        // 挂载 2×2 独立 PiP 黑画布供系统画中画取帧
        pictureInPicture.blackCanvas.translatesAutoresizingMaskIntoConstraints = false
        pictureInPicture.blackCanvas.isUserInteractionEnabled = false
        view.addSubview(pictureInPicture.blackCanvas)
        NSLayoutConstraint.activate([
            pictureInPicture.blackCanvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pictureInPicture.blackCanvas.topAnchor.constraint(equalTo: view.topAnchor),
            pictureInPicture.blackCanvas.widthAnchor.constraint(equalToConstant: 2),
            pictureInPicture.blackCanvas.heightAnchor.constraint(equalToConstant: 2),
        ])
        applyLayoutMode()
        restoreInlineVideoSurface()
        updateVideoAspect()
        receiver.onLog = { [weak self] in self?.log($0) }
        receiver.onControlConnected = { [weak self] in self?.sameDevice.didConnectControl() }
        receiver.onVideo = { [weak self] data, codec in
            guard let self, self.running else { return }
            self.lastSessionActivityAt = Date()
            // Nothing local is visible in the background without PiP: save the decoding work.
            if UIApplication.shared.applicationState == .background && !self.pictureInPicture.canKeepSessionInBackground {
                self.skippedLocalVideo = true; return
            }
            do {
                try self.videoSurface.enqueue(accessUnit: data, codec: codec)
                if !self.displayedVideo {
                    self.displayedVideo = true
                    self.inlineVideoContainer.isHidden = false
                    self.statusLabel.text = CWL("正在显示 CarPlay")
                    self.updatePreviewCover()
                    self.refreshHomeStatus()
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.log(CWL("视频已送入本机显示层"))
                    if UIDevice.current.userInterfaceIdiom == .pad { self.showFullscreen() }
                    self.updatePictureInPicturePolicy()
                }
                self.pictureInPicture.sourceMayBeReady()
            } catch {
                self.statusLabel.text = CWL("视频显示异常")
                self.log(CWL("视频显示失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        videoSurface.onLog = { [weak self] in self?.log($0) }
        videoSurface.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            // In the background without PiP nothing is drawn locally; asking for keyframes then
            guard UIApplication.shared.applicationState != .background || self.pictureInPicture.canKeepSessionInBackground else { return }
            self.receiver.requestKeyFrame(reason: reason)
        }
        videoSurface.onTouches = { [weak self] points in
            self?.receiver.touches(source: "local", points)
            self?.refreshFullscreenExitButton()
        }
        receiver.onPandaState = { [weak self] message in
            guard let self, self.running, self.outputMode == .panda else { return }
            self.updatePandaStatus(message)
        }
        receiver.onCfmotoMediaSize = { [weak self] width, height in
            guard let self, self.running, self.outputMode == .panda else { return }
            self.negotiatedCarSize = (width, height)
            if var plan = self.liveDisplay {
                plan.width = width; plan.height = height
                self.liveDisplay = plan
            }
            self.updateVideoAspect()
            self.refreshCarSizeLabels()
            self.log(CWL("车机协商尺寸：{1}×{2}（已按车机上报值做 16 对齐并统一编码/标注）", [String(width), String(height)]))
        }
        receiver.onCfmotoStallRestart = { [weak self] reason in
            guard let self, self.running else { return }
            // 断画面不再先重连一次，直接关掉 CarPlay 再打开把画面拉起来。
            // 这里只留一个很短的防抖，避免同一次断链连着触发两遍重启。
            let now = Date()
            guard now.timeIntervalSince(self.lastPandaStallRestart) >= 5 else {
                self.log(CWL("断画面已在重启中，忽略重复触发"))
                return
            }
            // 坏环境（Siri 一直占着音频、源头一直没画面）里别每 3 秒重启一次，
            // 90 秒内最多自动拉 4 次，再不行就把控制权交回给人。
            if now.timeIntervalSince(self.stallRestartWindowStart) > 90 {
                self.stallRestartWindowStart = now
                self.stallRestartCount = 0
            }
            guard self.stallRestartCount < 4 else {
                self.log(CWL("90 秒内已自动恢复 4 次仍不稳，先不再自动重启：请在手机上结束 Siri/导航后点一次「启动 CarPlay」"))
                return
            }
            self.stallRestartCount += 1
            self.lastPandaStallRestart = now
            self.log(CWL("画面断联，不重试，直接关掉 CarPlay 再打开（{1}）", [String(describing: reason)]))
            self.restartCarPlay(reason: CWL("画面断联，直接重启 CarPlay"))
        }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了 Panda 车辆按钮"))
            self.hideFullscreen(); self.revealSettings()
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning {
                    // 画中画没起来时先别停投屏：把静音保活补上，进程活着链路就不会被系统掐断。
                    if self.keepAlive.start() {
                        self.log(CWL("画中画没起来，自动打开后台保持撑住投屏"))
                    } else {
                        self.stop(CWL("画中画没起来且后台保持没在跑"))
                    }
                }
            } else if !self.pictureInPicture.isActive, !self.pictureInPicture.isStarting {
                // 别把这条写进状态栏：状态栏是「连接状态」，写进去会一直挂着错文案，
                // 用户看到的就是「明明连着、还显示画中画未开启」。只记日志。
                self.log(CWL("画中画没起来，可回 App 点一次「画中画」重试"))
            } else {
                self.log(CWL("画中画报了启动失败，但系统画中画已在运行：不改状态、不停投屏"))
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                // 倒车/车机切屏时车机会掐掉 CarPlay 视频，系统顺手把画中画收走。
                // 这不是用户要停投屏，不能收摊：先把后台保持补回来，再反复重开画中画，等车机回来。
                if !self.keepAlive.isRunning { _ = self.keepAlive.start() }
                self.schedulePictureInPictureRecovery()
            } else {
                self.resumeLocalVideo()
                // 小窗已经收掉了，把画面放回首页车卡/导航页（之前被小窗占着没法搬）。
                self.restoreVideoSurface()
                self.updatePreviewCover()
                self.view.layoutIfNeeded()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        keepAlive.onRecovered = { [weak self] in self?.verifySessionAfterKeepAlive() }
        let recoveryWatchdog = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkSessionRecovery()
        }
        RunLoop.main.add(recoveryWatchdog, forMode: .common)
        sessionWatchdog = recoveryWatchdog
        let wifiWatcher = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshHomeWiFiName()
        }
        RunLoop.main.add(wifiWatcher, forMode: .common)
        wifiNameTimer = wifiWatcher
        refreshHomeWiFiName()
        // Siri/导航一接管音频就让编码降档，别等 -12903 把画面卡死（1.2.3-206 的做法）。
        MediaPressureGuard.shared.start { [weak self] message in self?.log(message) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] in
            guard let self, self.running, !self.userStopped else { return }
            let reason = CWL("CarPlay 接收端报错")
            self.wantsAutoRecovery = true
            // 保留后台层（保活/画中画），否则系统马上把 App 挂起，重启定时器跑不起来
            self.stop(reason, preserveBackground: true)
            self.startRecovery(reason: reason)
        }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            self.statusLabel.text = CWL("正在连接 CarPlay…")
            self.scheduleStartupHint()
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            guard let self, self.running, !self.userStopped else { return }
            self.stop(CWL("同屏连接结束：{1}", [String(describing: message)]))
            self.statusLabel.text = message
        }
        wifiPathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshNetworkAddresses()
                // 车机热点回来了（或手机刚连上它）：立刻探一次车机，能通就自动连回去，
                // 不用等 12 秒那轮定时、也不用用户点一下。
                guard path.status == .satisfied, !self.running, !self.userStopped else { return }
                HotspotAutoStart.shared.probeSoon()
            }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "guodutongxun.wifiPath"))
        loadIdentity()
        loadWiFiPassword()
        // 之前预设页被锁过、字段可能空着：启动时先把已选预设填回来，免得 SSID 空着去起流。
        if (ssidField.text ?? "").isEmpty,
           let preset = WiFiPresetStore.selected() ?? WiFiPresetStore.presets().first {
            applyWiFiPreset(preset)
        }
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(stopCastFromLockScreen), name: .pandaStopRequested, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(connectFromShortcut), name: .pandaConnectRequested, object: nil)
        // 车机热点自动起流：App 常驻后台时探测车机 10930，通了就在后台直接开始投屏，锁屏也生效。
        HotspotAutoStart.shared.onLog = { [weak self] text in self?.log(text) }
        HotspotAutoStart.shared.onTrigger = { [weak self] in
            guard let self, self.hotspotAutoStartEnabled else { return }
            guard !self.running, !self.waitingForNetwork else { return }
            // 人正在输密码、或设置页还开着：这时插进来会收掉键盘、把设置页锁掉，什么都填不成。
            guard !self.isTypingInField, self.presentedViewController == nil else { return }
            // 用户手动点过停止就别替他连回去：等冷却期过了、或他自己点一次再说。
            guard !self.userStopped else { return }
            // 人正在输 Wi-Fi 密码、或开着设置页时一律不自动连：自动连接会 endEditing 收键盘，
            // 甚至把设置页锁成不可编辑，结果就是“密码还没输完就不让输了”。
            if self.isTypingInField || self.presentedViewController != nil {
                self.log(CWL("正在输入或设置中，自动连接先让开（20 秒后再看）"))
                HotspotAutoStart.shared.pause(for: 20)
                return
            }
            // 预设网络都没配（Wi-Fi 密码空着）时不要一直空转：暂停 10 分钟，并说清原因。
            // 但如果手机已经连在 GEELY 车机热点上，本来就不需要密码，照常往下走。
            if !self.openNetworkSwitch.isOn, (self.passwordField.text ?? "").isEmpty, !self.joinedCarHotspot {
                self.log(CWL("还没设置车机 Wi-Fi 密码，自动连接暂停 10 分钟：在设置里填一次密码就会恢复"))
                HotspotAutoStart.shared.pause(for: 600)
                return
            }
            self.log(CWL("检测到车机热点，后台自动开始投屏"))
            self.toggleReceiver()
        }
        HotspotAutoStart.shared.begin()
        BackgroundRefresh.shared.onWake = { [weak self] _ in
            guard let self, self.running, !self.userStopped else { return }
            if self.keepAliveSwitch.isOn, !self.keepAlive.isRunning, self.keepAlive.start() {
                self.log(CWL("后台刷新被系统唤醒，静音保活已重新拉起"))
            }
        }
        BackgroundRefresh.shared.onLog = { [weak self] text in self?.log(text) }
        LiveCastRunner.shared.onLog = { [weak self] text in self?.log(text) }
    }
    deinit {
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        refreshWiFiPresetMenu(); refreshNetworkSummary()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? UInt8(36) : UInt8(channelText)
        guard !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            // 预设填好了就把「没密码暂停 10 分钟」的锁解掉，车机还在就立刻能自动连。
            HotspotAutoStart.shared.resume()
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func hotspotAutoStartChanged() {
        UserDefaults.standard.set(hotspotAutoStartSwitch.isOn, forKey: "hotspotAutoStart")
        hotspotAutoStartEnabled = hotspotAutoStartSwitch.isOn
        HotspotAutoStart.shared.setEnabled(hotspotAutoStartSwitch.isOn)
        if hotspotAutoStartSwitch.isOn { HotspotAutoStart.shared.begin() }
        HotspotAutoStart.shared.resume()
        log(CWL("车机热点自动连接：{1}", [hotspotAutoStartSwitch.isOn ? CWL("已开启") : CWL("已关闭")]))
    }

    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }

    /// Size, frame rate and codec for the next session from the settings, the known head-unit
    /// screen and any lighter level chosen by CWL("自动重启").
    /// 熊猫模式的图标大小。
    /// iOS 26/27 的 CarPlay 主界面是按分辨率等比排版的：把渲染分辨率从 1024 改成 1146
    /// 再铺回 1024，等于原地缩放一进一出，车机上一点变化都没有（iOS 17 上那种
    /// 「改分辨率=改图标」的固定像素排版已经没有了）。
    /// 现在按 CarPlay 真正的伸缩参数走：渲染分辨率钉死 1024×496（和车机面板 1:1），
    /// 只改 /info 里 display 的 widthPhysical（毫米）——毫米给小的，手机的 dpi 变高，
    /// 车机上的图标、文字、Dock 整体变大；给大的就变小。
    private var pandaIconWidthMM: Int {
        ReceiverConfiguration.iconSizes[min(max(0, iconSizeControl.selectedSegmentIndex),
                                           ReceiverConfiguration.iconSizes.count - 1)].widthMM
    }

    /// 熊猫 MINI 车机面板 1024×496（16 的整数倍，CarPlay 排版整块对齐）。
    /// 车机协商、向手机请求的画布、触控分母、UI 标注统一为 1024×496。
    private var pandaCarPlayHeight: Int { 496 }


    private func planDisplay() -> DisplayPlan {
        // 熊猫 MINI 车机面板按 1024×496 渲染，图标大小走宽毫米；车机上报 ReqConfig 后再按车机协商值刷新。
        return DisplayPlan(width: 1024, height: pandaCarPlayHeight, fps: 30, codec: .h264,
                           iconWidthMM: pandaIconWidthMM)
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
    private func updateVideoAspect() {
        // 首次进入时还没有约束，必须就地创建，否则容器高度为 0、首屏看不到画面。
        videoHeight?.isActive = false
        let plan = running ? (liveDisplay ?? planDisplay()) : planDisplay()
        let width = plan.width, height = plan.height
        guard width > 0, height > 0 else { return }
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                   multiplier: CGFloat(height) / CGFloat(width))
        // 低优先级会被 stack 压成 0 高，首屏就看不到画面了。
        videoHeight?.priority = .required
        videoHeight?.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, UIApplication.shared.applicationState == .active { keepAlive.start() }
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        // App 自身强制浅色了（window.overrideUserInterfaceStyle + Info.plist），
        // 所以「跟随系统」不能再读 traitCollection，改读屏幕本身的深浅，否则车机永远不进夜间。
        case .system: night = UIScreen.main.traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    private func makeControlButton(_ control: CarPlayControl) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: control.symbol)
        configuration.baseForegroundColor = Self.pandaBrandBlue
        configuration.background.backgroundColor = Self.pandaBrandBlue.withAlphaComponent(0.10)
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .zero
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.receiver.press(control)
        })
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 40),
            button.heightAnchor.constraint(equalToConstant: 40)
        ])
        button.accessibilityLabel = control.title
        button.showsLargeContentViewer = true; button.largeContentTitle = control.title
        return button
    }
    /// The keys worth a button on a touch screen; knob up/down/select stay on keyboards.
    private static let barControls: [CarPlayControl] = [.home, .back, .siri, .previous, .playPause, .next, .hookSwitch]

    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let plan = planDisplay()
        config.rightHandDrive = false
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        if carButtonSwitch.isOn {
            config.oemIconPNG = Self.normalizedVehicleIcon(customVehicleIcon ?? Self.carButtonIcon)
            config.oemIconLabel = String((nameField.text ?? "").prefix(12)).isEmpty ? "熊猫" : String((nameField.text ?? "").prefix(12))
        }
        log(CWL("画面计划：{1}×{2} @ {3} FPS {4}", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]))
        log(CWL("图标大小：{1}（屏幕物理宽 {2} 毫米）", [String(describing: ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].title), String(describing: plan.iconWidthMM)]))
        let pandaAddress = (pandaAddressField.text ?? "").trimmingCharacters(in: .whitespaces)
        config.cfmotoProfile = .sixInch
        config.cfmotoAddress = pandaAddress.isEmpty ? nil : pandaAddress
    }
    @objc private func toggleSettings() { revealSettings() }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard fullscreenContainer != nil, UIDevice.current.userInterfaceIdiom == .pad else { return .all }
        return .landscape
    }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        detachVideoSurface()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        // 全屏始终显示退出按钮：车机自带返回键时也保留，避免车机侧返回键被 CarPlay 占用后点不出去。
        addFullscreenExitButton(to: container)
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        if UIDevice.current.userInterfaceIdiom == .pad {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { [weak self] _ in
                self?.log(CWL("正在调整为横屏全屏"))
            }
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        // 参照用户给的样式：透明圆底 + 细白描边 + 黑色尖角箭头（不是实心三角）。
        let icon = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .bold))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.45).cgColor
        exit.layer.shadowOpacity = 0
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreVideoSurface()
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        NSLayoutConstraint.deactivate(homePreviewConstraints)
        inlineVideoConstraints = []
        homePreviewConstraints = []
        inlineVideoContainer.isHidden = false
        inlineVideoContainer.addSubview(videoSurface)
        videoSurface.isUserInteractionEnabled = true
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func refreshNetworkSummary() {
        updateCapLabel()
    }
    // MARK: 读取当前 Wi-Fi（名称 + 本机存过的密码）

    /// 设置里那一行的动作：读当前网络名，再把这个网络存过的密码带出来一起填好。
    private func readCurrentWiFi() {
        guard !running else {
            alert(CWL("投屏中"), CWL("先停止投屏，再读取当前 Wi-Fi。"))
            return
        }
        if locationManager.authorizationStatus == .notDetermined {
            awaitingReadResult = true
            awaitingNetworkPermission = true
            locationManager.requestWhenInUseAuthorization()
            return
        }
        performReadCurrentWiFi()
    }

    private func performReadCurrentWiFi() {
        let status = locationManager.authorizationStatus
        let located = status == .authorizedWhenInUse || status == .authorizedAlways
        // 不再看构建开关：主页能读到名称就说明这份签名带得上「访问 Wi-Fi 信息」，
        // 这里跟着用同一条读法，读不到再走老接口兜底。
        guard located else {
            finishReadCurrentWiFi(ssid: nil, note: CWL("没有定位权限，读不到 Wi-Fi 名称。"))
            return
        }
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                if let ssid = network?.ssid, !ssid.isEmpty {
                    self.finishReadCurrentWiFi(ssid: ssid, note: nil)
                } else {
                    let legacy = self.legacyWiFiSSID()
                    self.finishReadCurrentWiFi(ssid: legacy,
                                               note: legacy == nil ? CWL("系统没有返回 Wi-Fi 名称。") : nil)
                }
            }
        }
    }

    private func finishReadCurrentWiFi(ssid systemSSID: String?, note: String?) {
        let fallback = WiFiPresetStore.ssidMatchingCurrentSubnet()
        guard let ssid = systemSSID ?? fallback, !ssid.isEmpty else {
            alert(CWL("没读到当前 Wi-Fi"), (note ?? "") + CWL("可以在「Wi-Fi 预设」里手动填写，或用「扫描车机二维码添加网络」导入。"))
            refreshWiFiPresetMenu()
            return
        }
        let bySubnet = systemSSID == nil
        ssidField.text = ssid
        networkNameChanged()
        WiFiPresetStore.upsert(ssid: ssid,
                               channel: UInt8(channelField.text.flatMap { Int($0) } ?? 36) ?? 36,
                               isOpen: openNetworkSwitch.isOn)
        WiFiPresetStore.select(ssid)
        // 密码只能在 App 自己存过的时候带出来：iOS 不允许读系统里已连接网络的密码。
        let stored = (try? WiFiCredentials.password(for: ssid)) ?? nil
        if let stored, !stored.isEmpty {
            passwordField.text = stored
            openNetworkSwitch.isOn = false
            passwordLoadedForSSID = ssid
            passwordStatus.text = CWL("已读取当前网络，密码来自本机保存的记录。")
        } else {
            passwordField.text = ""
            passwordLoadedForSSID = nil
            passwordStatus.text = CWL("已读到网络名称，但这个网络还没存过密码，请手动输入一次。")
        }
        refreshWiFiPresetMenu(); refreshNetworkSummary()
        let source = bySubnet ? CWL("\n（名称是按当前网段匹配出来的）") : ""
        let passwordLine = (stored?.isEmpty == false)
            ? CWL("\n密码：{1}", [String(describing: stored!)])
            : CWL("\n密码：这个网络还没存过，需要手动输入一次")
        alert(CWL("当前 Wi-Fi"), CWL("网络：{1}", [String(describing: ssid)]) + source + passwordLine)
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        if awaitingReadResult {
            awaitingReadResult = false
            performReadCurrentWiFi()
            return
        }
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork, needsNetworkDetails,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        do {
            // 锁屏时钥匙串是锁的，写密码会失败（errSecInteractionNotAllowed）。
            // 后台/锁屏时的重建本来就沿用已存的密码，这时跳过这次写。
            // 注意：restartingAutomatically 在 guardCarHotspot 的回调前就被复位成 false，
            // 只判它会把锁屏重建送进写钥匙串这条死路（实测：写完失败后静默 return，
            // 日志停在「图标大小」，看起来像重建卡住，实际一步都没起来）。
            // 没填名称/密码就不写钥匙串：以前这里会拿空 SSID 去写，
            // 顺带把一条空预设塞进网络预设列表，用户看到的就是"预设莫名其妙没了/多了一条空的"。
            if needsNetworkDetails, !config.ssid.isEmpty, !config.password.isEmpty {
                if UIApplication.shared.applicationState != .active {
                    log(CWL("锁屏状态下跳过 Wi-Fi 密码写入钥匙串，沿用已保存的密码"))
                } else {
                    try WiFiCredentials.save(config.password, for: config.ssid)
                }
            }
        }
        catch {
            if UIApplication.shared.applicationState != .active {
                log(CWL("锁屏时保存 Wi-Fi 密码失败（{1}），沿用已存密码继续重启", [String(describing: error.localizedDescription)]))
            } else {
                statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false
            }
        }
        // 空 SSID 只跳过预设相关的写，别把空预设塞进列表。
        if needsNetworkDetails, !config.ssid.isEmpty {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            WiFiPresetStore.noteSubnet(for: config.ssid)
            refreshWiFiPresetMenu()
        }
        saveDisplaySettings()
        saveHeadUnitOutput()
        UserDefaults.standard.set(config.name, forKey: "receiverName")
        return true
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("请通过 Documents/IdentityImport 导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
    }
    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    /// 小组件 / 锁屏 / 控制中心点了「开始连接」：没在运行就当点一下启动；已经在跑就回全屏。
    @objc private func connectFromShortcut() {
        log(CWL("收到小组件/控制中心的开始连接请求"))
        if running || waitingForNetwork {
            showFullscreen()
            return
        }
        toggleReceiver()
    }

    @objc private func toggleReceiver() {
        // 内部自动重启时绝不能走「停止」这一支：上次锁屏重建里 Wi-Fi 还没回来，
        // waitingForNetwork 是 true，于是每一步都被当成用户点停止，wantsAutoRecovery
        // 被清掉，之后解锁也不再自动回连（实测就是这么挂死的）。
        if !restartingAutomatically, running || waitingForNetwork {
            wantsAutoRecovery = false
            userStopped = true
            recoveryAttempts = 0
            autoRestartAttempt = 0
            // 内部自动重建也走这里，别把原因写死成「点了停止」，否则日志里
            // 分不清是用户手点还是程序自己重启的（排查闪屏最需要区分这一点）。
            negotiatedCarSize = nil
            refreshCarSizeLabels()
            stop(CWL(restartingAutomatically ? "自动重建 CarPlay（内部重启）" : "点了停止/切换按钮"))
            if !restartingAutomatically {
                log(CWL("手动停止：自动重连、热点探测与后台唤醒已全部关闭，需手动再启动"))
            }
            return
        }
        if restartingAutomatically {
            // 清掉上一次「等 Wi-Fi」留下的等待态，别让重建一进来就空转。
            waitingForNetwork = false
            networkStartupTask?.cancel()
            networkStartupTask = nil
        }
        // 车机热点校验：当前不是 GEELY 开头的热点就不让启动
        guardCarHotspot { [weak self] in self?.performToggleReceiver() }
    }

    /// 真正启动接收的那一段（过了车机热点校验才会走到这里）
    /// 用户正在某个输入框里打字（典型是输 Wi-Fi 密码）。
    /// 后台自动连接如果这时候闯进来，会 endEditing 把键盘收掉，人就没法接着输。
    private var isTypingInField: Bool {
        [nameField, ssidField, passwordField, channelField, pandaAddressField]
            .contains { $0.isFirstResponder }
    }

    /// 这次启动是不是「自动」发起的（车机热点探测/看门狗），而不是用户点的。
    private var pendingAutoStart = false

    private func performToggleReceiver() {
        // 新一轮启动先回到默认标注，等车机真正下发 ReqConfig 后按协商结果刷新。
        negotiatedCarSize = nil
        refreshCarSizeLabels()
        let autoTriggered = pendingAutoStart
        pendingAutoStart = false
        if autoTriggered, isTypingInField {
            log(CWL("正在输入内容，先不自动连接（输完、车机还在会自动再连）"))
            HotspotAutoStart.shared.pause(for: 20)
            return
        }
        if !restartingAutomatically { networkRestartCount = 0; HotspotAutoStart.shared.resume() }
        clearStartupHint()
        view.endEditing(true)
        refreshNetworkAddresses()
        let channel = UInt8(channelField.text ?? "") ?? 36
        guard (1...196).contains(channel) else {
            revealSettings(); statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 36。"); return
        }
        guard openNetworkSwitch.isOn || joinedCarHotspot || !(passwordField.text ?? "").isEmpty else {
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard let identity else { return }
        CarPlayAudio.prefersCarBluetooth = (soundOutput == .carBluetooth)
        let address = localCarPlayAddress ?? (restartingAutomatically ? lastKnownCarAddress : nil)
        guard let address else {
            if autoTriggered {
                log(CWL("手机现在没有 Wi-Fi 地址（车机热点也没连），本轮自动连接跳过"))
                HotspotAutoStart.shared.pause(for: 60)
                return
            }
            waitForLocalNetwork(); return
        }
        lastKnownCarAddress = address
        var config = ReceiverConfiguration(name: nameField.text ?? "熊猫", address: address,
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel, audioEnabled: false,
            deviceID: ReceiverConfiguration.persistentDeviceID())
        if !restartingAutomatically { autoRestarts = 0; lightLevel = 0 }
        configureDisplay(&config)
        do { try config.validate(requiresWiFiCredentials: !joinedCarHotspot) } catch {
            log(CWL("无法启动 CarPlay：{1}", [String(describing: error.localizedDescription)]))
            revealSettings(); statusLabel.text = error.localizedDescription; return
        }
        liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                  codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
        updateVideoAspect()
        guard saveSettings(config) else { log(CWL("保存设置失败，本次启动中止（不会再静默）")); return }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        userStopped = false
        HotspotAutoStart.shared.begin(); HotspotAutoStart.shared.resume()
        BackgroundRefresh.shared.resumeScheduling()
        running = true; sessionStartedAt = Date(); setEditing(false)
        applyLayoutMode(animated: true)
        // 新会话开始先清空上一轮残留的「已连接/投屏中」状态条文字。
        refreshHomeStatus()
        statusLabel.text = CWL("正在启动 CarPlay…")
        UIApplication.shared.isIdleTimerDisabled = true
        let startupID = UUID()
        localStartupID = startupID
        manualStopToken = UUID()
        receiver.onListening = { [weak self] port in
            guard let self, self.running, self.localStartupID == startupID else { return }
            var live = config; live.port = port
            self.sameDevice.start(configuration: live, identity: identity)
        }
        let startCallAt = ProcessInfo.processInfo.systemUptime
        receiver.start(configuration: config, identity: identity)
        let startMs = (ProcessInfo.processInfo.systemUptime - startCallAt) * 1000
        log(CWL("接收器启动调用返回：{1} ms", [String(format: "%.0f", startMs)]))
        watchStartupAddress(address)
    }
    private var localCarPlayAddress: String? {
        ReceiverConfiguration.wifiIPv4Address()
    }

    private func refreshNetworkAddresses() {
        refreshNetworkSummary()
    }

    private func waitForLocalNetwork() {
        waitingForNetwork = true
        setEditing(false)
        applyLayoutMode(animated: true)
        statusLabel.text = CWL("正在等待 Wi-Fi 分配 IP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for round in 0..<120 {
                if round > 0, round % 20 == 0 {
                    self?.log(CWL("仍在等 Wi-Fi 分配地址（已等 {1} 秒），热点连上就自动开始", ["\(round / 2)"]))
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let address = self.localCarPlayAddress
                // 锁屏重建时 App 不在前台，但保活/画中画还在跑，照样要把流起回来；
                // 只认前台会让锁屏自动重连永远等不到。
                let canStartNow = UIApplication.shared.applicationState == .active
                    || self.keepAlive.isRunning || self.pictureInPicture.isActive || self.restartingAutomatically
                if let address, address == candidate, canStartNow {
                    self.waitingForNetwork = false
                            self.setEditing(true)
                    self.restartingAutomatically = self.networkRestartCount > 0
                    self.toggleReceiver()
                    self.restartingAutomatically = false
                    return
                }
                candidate = address
            }
            guard let self else { return }
            self.waitingForNetwork = false
            if UIApplication.shared.applicationState != .active {
                // 锁屏时等不到地址（车机拆链会顺手关热点），别判死刑：继续等它回来再连。
                self.log(CWL("锁屏等 Wi-Fi 地址超时：15 秒后再试"))
                self.scheduleLockedRetry()
                return
            }
            self.stop(CWL("一直没拿到 Wi-Fi 地址"))
            self.statusLabel.text = CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, !self.displayedVideo else { return }
                let address = self.localCarPlayAddress
                self.refreshNetworkAddresses()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                guard let address, address != initialAddress || lostAddress, stableSamples >= 3,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log(CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                self.stop(CWL("启动期间 Wi-Fi 切换"))
                self.restartingAutomatically = true
                self.toggleReceiver()
                self.restartingAutomatically = false
                return
            }
        }
    }

    private func stop(_ reason: String = "", preserveBackground: Bool = false) {
        if !preserveBackground { endAutoRestartWindow(log: false) }
        if running, let startedAt = sessionStartedAt {
            let seconds = Int(Date().timeIntervalSince(startedAt))
            log(CWL("本次连接持续 {1} 秒（停止原因：{2}）", ["\(seconds)", reason.isEmpty ? CWL("未指明") : reason]))
        }
        sessionStartedAt = nil
        if !preserveBackground { LiveCastActivity.end() }
        localStartupID = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        running = false
        pandaHeadUnitConnected = false
        sessionHasVehicleButton = false
        pendingRestartReason = nil
        pipRecoveryWork?.cancel(); pipRecoveryWork = nil; pipRecoveryAttempts = 0
        if preserveBackground {
            // 自动重启只拆 CarPlay/亿连这一层，后台这层必须活着：
            // 画中画、锁屏卡片、音频后台会话一旦停掉，锁屏时 App 立刻被系统挂起，
            // 排好的重启定时器根本不会跑，只能等用户解锁才恢复。
            if !keepAlive.isRunning { _ = keepAlive.start() }
        } else {
            pictureInPicture.stop(); keepAlive.stop()
            if !restartingAutomatically {
                // 停止投屏即全部停下：关死自动恢复、热点 10930 探测、已排队的重建步骤与系统后台唤醒。
                userStopped = true
                wantsAutoRecovery = false
                cancelLockedRetry()
                HotspotAutoStart.shared.halt()
                BackgroundRefresh.shared.cancelAll()
            }
        }
        skippedLocalVideo = false
        hideFullscreen()
        displayedVideo = false; didRequestImmediatePiP = false
        // 后台重建（锁屏回连）时小窗还在用这块图层：保留最后一帧继续重投，
        // 让小窗一直有新样本，系统才不会把 App 挂起；前台正常停止则清画面。
        let keepPicture = preserveBackground || pictureInPicture.isActive || pictureInPicture.isStarting
        videoSurface.reset(preservePicture: keepPicture)
        if keepPicture, videoSurface.hasPictureToKeepAlive {
            log(CWL("小窗还在：保留最后一帧继续喂，等回连"))
        }
        updatePreviewCover()
        receiver.onListening = nil
        if preserveBackground {
            sameDevice.stop(); receiver.stop()
        } else {
            // 手动停止：先让 AirPlay 会话干净结束并关闭接收，再销毁本机 iAP2 配件（避免先拔 iAP2 让系统当成闪断挂起会话）。
            let stopToken = UUID()
            manualStopToken = stopToken
            receiver.stopGracefully { [weak self] in
                guard let self else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, self.manualStopToken == stopToken, !self.running else { return }
                    self.sameDevice.stopAndLog()
                }
            }
        }
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        applyLayoutMode(animated: true)
        if identity != nil { statusLabel.text = CWL("已停止") }
        log(CWL("CarPlay 接收已停止"))
    }

    // MARK: - 画中画被系统收走后的自动恢复（倒车场景）

    private func schedulePictureInPictureRecovery() {
        pipRecoveryWork?.cancel()
        pipRecoveryAttempts = 0
        stepPictureInPictureRecovery()
    }

    /// 开画中画之前先把源图层摆正。
    /// 系统是照这块图层的尺寸和比例建小窗的：比例不对，小窗就成了「上面一帧、下面一片黑」。
    /// 首页车卡本身就是 2:1，这时候不用搬；在导航页/全屏里（竖屏或别的比例）才搬回比例正确的容器。
    private func preparePictureInPictureSource() {
        pictureInPicture.blackCanvas.start()
    }

    private func stepPictureInPictureRecovery() {
        guard running, !userStopped, pictureInPictureTiming.selectedSegmentIndex != 0 else { return }
        if pictureInPicture.isActive { return }
        guard UIApplication.shared.applicationState == .background else { return }
        if pipRecoveryAttempts >= 40 {
            log(CWL("系统画中画 80 秒没能恢复，停止投屏"))
            stop(CWL("画中画 80 秒没恢复"))
            return
        }
        if !keepAlive.isRunning { _ = keepAlive.start() }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, !self.userStopped else { return }
            if self.pictureInPicture.isActive { return }
            self.preparePictureInPictureSource()
            _ = self.pictureInPicture.start()
            self.stepPictureInPictureRecovery()
        }
        pipRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// 画中画占位画面：粉色渐变 + 一句「正在连接车机」，避免没有首帧时画中画是一片黑。
    private lazy var pipPlaceholderImage: UIImage = {
        let size = CGSize(width: 1024, height: 496)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            let cg = context.cgContext
            let colors = [UIColor(red: 1.0, green: 0.90, blue: 0.93, alpha: 1).cgColor,
                          UIColor(red: 0.97, green: 0.68, blue: 0.78, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: colors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero,
                                      end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let title = CWL("熊猫车机互联") as NSString
            title.draw(in: CGRect(x: 0, y: 196, width: size.width, height: 56),
                       withAttributes: [.font: UIFont.systemFont(ofSize: 34, weight: .heavy),
                                        .foregroundColor: UIColor(red: 0.545, green: 0.078, blue: 0.216, alpha: 1),
                                        .paragraphStyle: paragraph])
            let hint = CWL("正在连接车机…") as NSString
            hint.draw(in: CGRect(x: 0, y: 256, width: size.width, height: 40),
                      withAttributes: [.font: UIFont.systemFont(ofSize: 24, weight: .medium),
                                       .foregroundColor: UIColor(red: 0.545, green: 0.078, blue: 0.216, alpha: 0.7),
                                       .paragraphStyle: paragraph])
        }
    }()

    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
    /// 首页预览卡直接显示 CarPlay 实时画面，并把图层提到最前。
    private func updatePreviewCover() {
        inlineVideoContainer.isHidden = false
        inlineVideoContainer.bringSubviewToFront(videoSurface)
    }

    @objc private func modeChanged() {
        heading.attributedText = NSMutableAttributedString(string: CWL("熊猫 MINI"))
        refreshNetworkSummary()
        startButton.isEnabled = identity != nil
        if !running { applyLayoutMode() }
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("准备就绪")
        refreshCurrentNetwork(requestPermission: false)
    }
    private func setEditing(_ value: Bool) {
        [nameField, ssidField, passwordField, channelField, pandaAddressField].forEach { $0.isEnabled = value }
        openNetworkSwitch.isEnabled = value
        iconSizeControl.isEnabled = value
        [carButtonSwitch].forEach { $0.isEnabled = value }
    }
    @objc private func willResignActive() {
        guard running else { return }
        // Normally already running; retry if foreground activation failed.
        if keepAliveSwitch.isOn { keepAlive.start() }
        // 切出去这一刻自己就把画中画拉起来（`.inactive` 阶段系统才允许），
        // 别等 didEnterBackground，那时系统会拒掉，CarPlay 画面随后就停，车机反复断连。
        // 注意：这里不要再做布局/喂帧（会晃一下源图层，系统就拒第一次请求）。
        // 「画中画开启时机 = 关闭」时不能拉起画中画，只走静音保活。
        if pictureInPictureTiming.selectedSegmentIndex != 0 {
            pictureInPicture.beginLeavingApp()
            nudgePictureInPicture()
        }
    }

    private var pipNudgeWork: DispatchWorkItem?
    /// 退出 App 那一刻，系统常常先拒掉第一、第二次请求（源图层刚交出去、状态还没切完），
    /// 表现就是「要点好几次 / 退出好几秒才出小窗」。这里每 0.3 秒补推一次，
    /// 进后台也继续补（实测进后台后系统仍可能同意），起来了立刻停。
    private func nudgePictureInPicture(_ attempt: Int = 0) {
        pipNudgeWork?.cancel()
        guard attempt < 12, pictureInPictureTiming.selectedSegmentIndex != 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            if self.pictureInPicture.isActive || self.pictureInPicture.isStarting { return }
            self.pictureInPicture.retryStart()
            // 源图层还没就绪（刚 flush / 等关键帧）时，催一路新关键帧，别干等。
            if !self.videoSurface.isReadyForPictureInPicture {
                self.receiver.requestKeyFrame(reason: CWL("画中画源未就绪"))
            }
            self.nudgePictureInPicture(attempt + 1)
        }
        pipNudgeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
    @objc private func becameActive() {
        pipNudgeWork?.cancel()
        pipNudgeWork = nil
        refreshNetworkAddresses()
        refreshHomeWiFiName()
        // 一进 App 就先探一次车机：原来是 12 秒一轮的固定探测，而且候选里没有当前网段，
        // 这台车机在 192.168.3.1 上就一直探不到，看起来像「没有自动连接」。
        HotspotAutoStart.shared.probeSoon()
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(true)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        resumeLocalVideo()
        pictureInPicture.sourceMayBeReady()
        // 小窗收掉后把实时画面放回原来的位置：不收这一次，首页车卡会停在黑底上（228 实测就是这样）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.running else { return }
            self.restoreVideoSurface()
            self.updatePreviewCover()
            self.view.layoutIfNeeded()
        }
        if running, keepAliveSwitch.isOn { keepAlive.start() }
        if let reason = pendingRestartReason {
            pendingRestartReason = nil
            restartCarPlay(reason: reason, forPerformance: true)
        } else if !running, !userStopped,
                  !isTypingInField, presentedViewController == nil {
            // 进 App 后不再自动启动 CarPlay：之前这里无条件 startRecovery，
            // 人一进 App 就被抓去起流，密码都输不完，还会把界面锁成「取消连接」。
            // 现在只在确实断过一次、且还没被用户停掉时，才等他自己点「启动本机 CarPlay」。
            log(CWL("回到 App：不自动启动 CarPlay，点「启动本机 CarPlay」再连"))
        }
    }
    @objc private func pictureInPictureTimingChanged() {
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

    private func updatePictureInPicturePolicy() {
        let timing = pictureInPictureTiming.selectedSegmentIndex
        if timing == 0 {
            // 用户明确选择「关闭」：收起已起的画中画，也不要再自动/补推启动。
            pictureInPicture.stop()
        } else if running {
            pictureInPicture.blackCanvas.start()
        } else {
            pictureInPicture.blackCanvas.stop()
        }
        pictureInPicture.setAutomatic(running && timing != 0)
        guard running, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        // timing == 2 就是要在前台出画面后立刻起画中画，必须带 force 放行前台限制。
        _ = pictureInPicture.start(force: true)
    }

    // MARK: Follow the head unit



    /// 保活刚把静音播放抢回来时主动核一次会话。
    /// 进程活下来不代表 CarPlay 还在：断链常常发生在挂起那段，而 2 秒看门狗在锁屏时不跑。
    /// 锁屏期间重建失败后每 15 秒再试一次：iOS 对新会话有限制，早一秒晚一秒都不同，
    /// 一直试到成功或回前台为止，免得整段时间都干等解锁。
    private func scheduleLockedRetry() {
        guard !userStopped, UIApplication.shared.applicationState != .active, lockedRetryCount < 30, lockedRetryWork == nil else { return }
        lockedRetryCount += 1
        log(CWL("锁屏时还没起来：1.5 秒后再试（第 {1} 次，最多 30 次）", ["\(lockedRetryCount)"]))
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lockedRetryWork = nil
            guard !self.userStopped, !self.running, UIApplication.shared.applicationState != .active else { return }
            self.recoveryAttempts = 0
            self.lastRecoveryAttemptAt = .distantPast
            self.log(CWL("锁屏重试开始：第 {1} 次就地重建", ["\(self.lockedRetryCount)"]))
            self.startRecovery(reason: CWL("锁屏重试"))
        }
        lockedRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func cancelLockedRetry() {
        lockedRetryWork?.cancel()
        lockedRetryWork = nil
        lockedRetryCount = 0
    }

    private func verifySessionAfterKeepAlive() {
        if userStopped { return }
        if running {
            let idle = Date().timeIntervalSince(lastSessionActivityAt)
            guard idle > 12 else { return }
            log(CWL("保活恢复后核对：会话已 {1} 秒没动静，重建 CarPlay", [String(format: "%.0f", idle)]))
            restartCarPlay(reason: CWL("保活恢复后会话静默"))
        } else if wantsAutoRecovery {
            log(CWL("保活恢复后核对：CarPlay 已不在运行，立刻恢复"))
            startRecovery(reason: CWL("保活恢复后核对"))
        }
    }

    /// 意外断连后的自动恢复：带次数上限和最短间隔，避免坏环境下无限重启空转。
    /// 后台/锁屏时先排队，回到前台立刻补一次（挂起期间定时器不会跑）。
    private func startRecovery(reason: String) {
        guard !userStopped else { return }
        guard Date().timeIntervalSince(lastRecoveryAttemptAt) > 3 else { return }
        // 手机根本没连 Wi-Fi（也没记住过车机地址）：重试多少次都起不来，只会一直空转、
        // 还把界面锁成「取消连接」。等 Wi-Fi 真连上、热点探测再叫醒。
        guard localCarPlayAddress != nil || lastKnownCarAddress != nil else {
            log(CWL("现在没有 Wi-Fi 地址，自动恢复先不试了：连上车机热点后会自动继续"))
            return
        }
        guard recoveryAttempts < 3 else {
            log(CWL("连续 {1} 次自动恢复都没成功，请手动点一次「启动 CarPlay」", ["\(recoveryAttempts)"]))
            return
        }
        let active = UIApplication.shared.applicationState == .active
        // 锁屏断连也要能自己回来：只要静音保活还在跑（进程就还活着），用后台执行窗口
        // 把「关掉 → 重开」走完；保活已经没了才排队等回前台——挂起时定时器不会跑。
        guard active || keepAlive.isRunning || keepAliveSwitch.isOn else {
            log(CWL("断连时 App 在后台且保活没在跑，已排队：回到前台立刻恢复 CarPlay"))
            return
        }
        recoveryAttempts += 1
        lastRecoveryAttemptAt = Date()
        log(active ? CWL("连接意外中断，自动恢复第 {1} 次：{2}", ["\(recoveryAttempts)", String(describing: reason)])
                   : CWL("锁屏状态下断连，后台直接重建第 {1} 次：{2}", ["\(recoveryAttempts)", String(describing: reason)]))
        beginAutoRestartWindow()
        runAutoRestart(step: 1, level: lightLevel, count: autoRestarts)
    }

    private func restartCarPlay(reason: String, forPerformance: Bool = false) {
        guard running else { return }
        if forPerformance {
            guard autoRestarts < 2 else { return }
            autoRestarts += 1
        }
        let gap = Date().timeIntervalSince(lastRestartCarPlayAt)
        if gap < 3 {
            let wait = 3 - gap
            log(CWL("刚重启过 {1} 秒，等 {2} 秒再重启，免得来回断连", [String(format: "%.1f", gap), String(format: "%.1f", wait)]))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                if self.running {
                    self.restartCarPlay(reason: reason, forPerformance: forPerformance)
                } else if !self.userStopped {
                    self.startRecovery(reason: reason)
                }
            }
            return
        }
        lastRestartCarPlayAt = Date()
        log(CWL("自动重启 CarPlay：{1}", [String(describing: reason)]))
        let level = lightLevel, count = autoRestarts
        beginAutoRestartWindow()
        stop(CWL("自动重启 CarPlay（{1}）", [String(describing: reason)]), preserveBackground: true)
        statusLabel.text = CWL("正在按新的画面设置重启 CarPlay…")
        runAutoRestart(step: 1, level: level, count: count)
    }

    /// 重启窗口：向系统申请一段后台执行时间，配合保活的音频会话，
    /// 保证锁屏状态下也能把「关掉 → 重新启动 CarPlay」走完。
    private func beginAutoRestartWindow() {
        endAutoRestartWindow(log: false)
        autoRestartBgTask = UIApplication.shared.beginBackgroundTask(withName: "panda.autoRestartCarPlay") { [weak self] in
            guard let self else { return }
            self.log(CWL("自动重启的后台窗口到期，系统准备挂起 App"))
            self.endAutoRestartWindow(log: false)
        }
        if autoRestartBgTask != .invalid { log(CWL("已申请后台执行窗口，锁屏时也能完成重启")) }
        startRestartHeartbeat()
    }

    /// 重建期间每 0.3 秒在后台线程打一次心跳。
    /// 日志里出现「空档」时，靠它区分两种完全不同的故障：
    /// 心跳照常打 = 进程活着、是接收器那一步卡住；心跳也断了 = 整进程被系统挂起。
    /// 以前没有这条，只能靠猜。
    private func startRestartHeartbeat() {
        restartHeartbeat?.cancel()
        heartbeatTick = 0
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.heartbeatTick += 1
            let tick = self.heartbeatTick
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running == false || self.restartingAutomatically else { return }
                let app: String
                switch UIApplication.shared.applicationState {
                case .active: app = "前台"
                case .inactive: app = "切换中"
                case .background: app = "后台"
                @unknown default: app = "未知"
                }
                let bg = UIApplication.shared.backgroundTimeRemaining
                self.log(CWL("重建心跳 #{1}：App={2} 剩余后台时间={3}s 后台保持={4} 画中画={5}",
                              ["\(tick)", app, String(format: "%.0f", bg.isFinite ? bg : -1),
                               self.keepAlive.isRunning ? "在跑" : "已停",
                               self.pictureInPicture.isActive ? "在" : "无"]))
            }
        }
        restartHeartbeat = timer
        timer.resume()
    }

    private func stopRestartHeartbeat() {
        restartHeartbeat?.cancel()
        restartHeartbeat = nil
        heartbeatTick = 0
    }

    private func endAutoRestartWindow(log: Bool = true) {
        if autoRestartBgTask != .invalid {
            UIApplication.shared.endBackgroundTask(autoRestartBgTask)
            autoRestartBgTask = .invalid
            if log { self.log(CWL("后台执行窗口已释放")) }
        }
        stopRestartHeartbeat()
    }

    /// 停止之后必须真的把 CarPlay 再启动回来：关掉容易，起不来就是黑屏。
    /// 启动失败常见于锁屏时写钥匙串失败等，所以每次发起后核验 running，没起来换间隔重试，最多 3 次。
    private func runAutoRestart(step: Int, level: Int, count: Int) {
        // 断连后越早接回来越好：第 1 步 0.2 秒就重建（CarPlay 会话本身约 1 秒起来）。
        // 间隔压到 1 秒级是为了锁屏时能在十几秒内多打几轮——实测锁屏自己回连成功那次，
        // 是第 4 次尝试才起来的；15 秒一轮根本轮不到。
        let delays: [TimeInterval] = [0.2, 0.6, 1.2]
        let delay = delays[min(max(step - 1, 0), delays.count - 1)]
        autoRestartAttempt = step
        log(CWL("自动重启第 {1} 步：{2} 秒后重建 CarPlay 会话", ["\(step)", String(format: "%.1f", delay)]))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.userStopped else { return }
            guard !self.running else {
                self.log(CWL("自动重启第 {1} 步：会话已在运行，跳过", ["\(step)"]))
                return
            }
            self.lightLevel = level; self.autoRestarts = count
            self.statusLabel.text = CWL("正在按新的画面设置重启 CarPlay…")
            self.restartingAutomatically = true
            self.log(CWL("自动重启第 {1} 步：开始重建 CarPlay", ["\(step)"]))
            self.toggleReceiver()
            self.log(CWL("自动重启第 {1} 步：重建请求已发出，running={2}", ["\(step)", self.running ? "1" : "0"]))
            self.restartingAutomatically = false
            // 1.6 秒就核验：CarPlay 会话本身约 1 秒起来，起不来就赶紧换下一个间隔，
            // 否则三步串下来要等十几秒（用户感知就是「断了好久才回来」）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self, !self.userStopped else { return }
                if self.running {
                        self.endAutoRestartWindow()
                    self.wantsAutoRecovery = false
                    self.recoveryAttempts = 0
                    self.autoRestartAttempt = 0
                    self.cancelLockedRetry()
                    self.log(CWL("自动重启成功：CarPlay 会话已重新建立"))
                    if UIApplication.shared.applicationState != .active {
                        // 锁屏重建：小窗不能收。收掉就没画面喂系统了，App 立刻被挂起，
                        // 画面通道（10920）也就再回连不上——用户看到的就是「解锁才回连」。
                        // 小窗里先冻住旧帧，等新画面到了自己就活了。
                        self.schedulePictureInPictureRecovery()
                    }
                    return
                }
                if step < 3 {
                    self.log(CWL("自动重启第 {1} 步没起来，换个间隔再试", ["\(step)"]))
                    self.runAutoRestart(step: step + 1, level: level, count: count)
                } else {
                        self.endAutoRestartWindow()
                    self.log(CWL("自动重启连续 3 次没把 CarPlay 起来，请手动点一次「启动 CarPlay」"))
                    // 别把计数卡在 3：2 秒巡检只有计数为 0 时才敢再试，
                    // 卡住就等于之后再也不自动回连（解锁也只有人手动点才回来）。
                    self.autoRestartAttempt = 0
                    // 锁屏时 iPhone 常常要等一会儿才允许重新开 CarPlay，别就此撒手不管。
                    self.scheduleLockedRetry()
                }
            }
        }
    }

    /// CarPlay 的 OEM 车辆图标只接受正方形且边长 ≤ 192 像素的 PNG；
    /// 这里把任意图标（App 图标、用户自选照片）统一裁成 192×192 不透明方图，避免显示成空白块。
    private static func normalizedVehicleIcon(_ data: Data?) -> Data? {
        guard let data, let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        return squareOpaqueIconPNG(image: image)
    }

    /// 与默认 VehicleDefaultIcon.png 完全一致的 8-bit sRGB RGB 无透明通道方形 PNG：
    /// 避免 UIGraphicsImageRenderer 在广色域/HEIC 下默认扩展范围渲染出黑块或导出 16-bit RGBA 导致 CarPlay 解码黑图。
    private static func squareOpaqueIconPNG(image: UIImage) -> Data? {
        let side: CGFloat = 192
        let size = CGSize(width: side, height: side)
        UIGraphicsBeginImageContextWithOptions(size, true, 1.0)
        defer { UIGraphicsEndImageContext() }
        // 透明背景 PNG 垫白底；普通照片因居中铺满整个 192x192 不会露出底色。
        UIColor.white.setFill()
        UIRectFill(CGRect(origin: .zero, size: size))
        let scale = max(side / image.size.width, side / image.size.height)
        let width = image.size.width * scale, height = image.size.height * scale
        image.draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        return UIGraphicsGetImageFromCurrentImageContext()?.pngData()
    }

    /// CarPlay 车辆按钮的默认图标：直接用 App 图标（熊猫开粉色 mini）。
    private static let carButtonIcon: Data? = {
        if let icon = UIImage(named: "VehicleDefaultIcon")?.pngData() { return icon }
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.18, green: 0.55, blue: 1, alpha: 1).cgColor, UIColor(red: 0.04, green: 0.32, blue: 0.86, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let symbol = UIImage(systemName: "car.side.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            if let symbol {
                symbol.draw(in: CGRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
            }
        }
        return image.pngData()
    }()
    private func resumeLocalVideo() {
        guard running else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
    @objc private func foregrounded() {
        cancelLockedRetry()
        refreshNetworkAddresses()
        guard running else {
            if !waitingForNetwork { modeChanged() }
            return
        }
        // Light/dark changes were ignored while off screen; send the current state once.
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }
    @objc private func backgrounded() {
        guard running else { return }
        startLiveActivity()
        if keepAliveSwitch.isOn { BackgroundRefresh.shared.schedule() }
        // willResignActive may have failed to start it (e.g. the session was busy); try once more
        // before deciding the session cannot survive in the background.
        if keepAliveSwitch.isOn, !keepAlive.isRunning, keepAlive.start() { log(CWL("后台保持在进入后台时重试成功")) }
        if canRunInBackground {
            LiveCastActivity.refresh(detail: keepAlive.isRunning ? CWL("后台投放") : CWL("画中画投放"))
            log(keepAlive.isRunning ? CWL("App 已进入后台，CarPlay 继续运行") : CWL("App 已进入后台，由画中画保持运行"))
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarPlay"))
            stop(CWL("后台没有保活手段"))
        }
    }
    /// 起投屏后把锁屏/灵动岛胶囊挂上；已在运行时只更新文字。
    private func startLiveActivity() {
        guard running else { return }
        LiveCastActivity.begin(deviceName: nameField.text?.isEmpty == false ? (nameField.text ?? "车机") : "车机")
        LiveCastActivity.refresh(detail: outputMode == .panda ? CWL("后台投放") : CWL("正在投屏"))
    }

    @objc private func stopCastFromLockScreen() {
        log(CWL("锁屏卡片上点了停止，正在停止投屏"))
        stop(CWL("锁屏卡片停止"))
    }

    /// 日志正文：优先用内存里的行，退回日志视图里已经渲染的文字。
    private func currentLogText() -> String {
        var parts: [String] = []
        if !keyLines.isEmpty {
            parts.append("【关键事件（不参与滚动淘汰）】")
            parts.append(keyLines.joined(separator: "\n"))
        }
        let fromLines = lines.joined(separator: "\n")
        if fromLines.isEmpty, let rendered = logView.text, !rendered.isEmpty {
            parts.append(rendered)
        } else if !fromLines.isEmpty {
            parts.append("【完整日志】")
            parts.append(fromLines)
        }
        let crashes = CrashReporter.recentSummary()
        if !crashes.isEmpty { parts.append(crashes) }
        return parts.joined(separator: "\n")
    }

    /// 写剪贴板：用 setItems 明确声明纯文本，写完核对 changeCount，
    /// 避免出现「提示已复制、粘出来是空的」。
    @discardableResult
    private func copyToPasteboard(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let pasteboard = UIPasteboard.general
        let before = pasteboard.changeCount
        pasteboard.setItems([[UTType.utf8PlainText.identifier: text]],
                            options: [.expirationDate: Date().addingTimeInterval(60 * 30)])
        return pasteboard.changeCount != before || pasteboard.string == text
    }

    @objc private func copyLog() {
        let text = currentLogText()
        guard !text.isEmpty else {
            alert(CWL("没有日志"), CWL("日志还是空的，先启动一次 CarPlay 再复制。"))
            return
        }
        let count = text.split(separator: "\n").count
        if copyToPasteboard(text) {
            alert(CWL("已复制"), CWL("共 {1} 行，{2} 字。", [String(count), String(text.count)]))
        } else {
            alert(CWL("复制失败"), CWL("系统没有接受这次剪贴板写入，改用「分享日志」导出成文件。"))
        }
    }

    /// 仓库的「新建议题」页，反馈按钮直接跳这里。





    /// 日志导出成 txt 再走系统分享：剪贴板被系统拦掉时的兜底。
    private func shareLog() {
        let text = currentLogText()
        guard !text.isEmpty else {
            alert(CWL("没有日志"), CWL("日志还是空的，先启动一次 CarPlay 再导出。"))
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("熊猫日志.txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            alert(CWL("导出失败"), error.localizedDescription)
            return
        }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = view
        (settingsNavigation ?? self).present(controller, animated: true)
    }

    /// 日志页刷新：NSString 长度算范围，位置夹在文本内，
    /// 避免把 NSRange 落在代理对中间（之前用 utf16.count-1 就会偶发闪退）。
    private func refreshLogView() {
        let text = lines.joined(separator: "\n")
        logView.text = text
        let length = (text as NSString).length
        guard length > 0 else { return }
        logView.scrollRangeToVisible(NSRange(location: length - 1, length: 1))
    }
    private static let logLimit = 2000

    /// 这些词一旦出现就是定位故障的关键行，单独留一份，防止被后面的刷屏挤掉。
    private func isKeyLine(_ message: String) -> Bool {
        let markers = ["断开", "重连", "链路", "失败", "超时", "错误", "崩溃", "闪退", "退出", "中断",
                       "10920", "10921", "10922", "授权", "关闭", "恢复", "暂停", "强制关键帧"]
        return markers.contains { message.localizedCaseInsensitiveContains($0) }
    }

    private func log(_ message: String) {
        let now = Date().timeIntervalSince1970
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        var line = "\(timestamp)  \(message)"
        // 两行之间超过 2 秒说明中间发生了停帧/挂起，明确标出来，避免看起来像"没事"。
        if lastLogAt > 0, now - lastLogAt > 2 {
            lines.append("\(timestamp)  ⏱ 空档 \(String(format: "%.1f", now - lastLogAt))s（疑似停帧/挂起）")
        }
        lastLogAt = now
        if isKeyLine(message), !keyLines.contains(line) {
            keyLines.append(line)
            if keyLines.count > 300 { keyLines.removeFirst(keyLines.count - 300) }
        }
        lines.append(line)
        if lines.count > ReceiverViewController.logLimit { lines.removeFirst(lines.count - ReceiverViewController.logLimit) }
        if logView.window != nil { refreshLogView() }
        NSLog("[guodutongxun] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.
    fileprivate func configureSettingsControls() {
        let defaults = UserDefaults.standard
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? true
        // 和 1.5 一样：图标大小 / 车辆按钮开关一改就落盘并刷新当前页面。
        [iconSizeControl, carButtonSwitch].forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        let hotspotOn = defaults.object(forKey: "hotspotAutoStart") as? Bool ?? false
        hotspotAutoStartSwitch.isOn = hotspotOn
        hotspotAutoStartEnabled = hotspotOn
        hotspotAutoStartSwitch.addTarget(self, action: #selector(hotspotAutoStartChanged), for: .valueChanged)
        HotspotAutoStart.shared.setEnabled(hotspotOn)
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        passwordField.isSecureTextEntry = true
        passwordField.textContentType = .password
        let savedPiPTiming = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? 1
        pictureInPictureTiming.selectedSegmentIndex = max(0, min(2, savedPiPTiming))
        defaults.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        defaults.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = defaults.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
        pandaAddressField.text = defaults.string(forKey: "pandaAddress")
        pandaAddressField.keyboardType = .numbersAndPunctuation
        pandaAddressField.placeholder = CWL("留空自动")
        pandaAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        nameField.addTarget(self, action: #selector(receiverNameChanged), for: .editingDidEnd)
        channelField.keyboardType = .numberPad
        [nameField, ssidField, passwordField, channelField, pandaAddressField].forEach {
            $0.returnKeyType = .done
            $0.addTarget($0, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            if $0.inputAccessoryView == nil {
                let field = $0
                let toolbar = UIToolbar()
                toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                    field?.resignFirstResponder()
                })]
                toolbar.sizeToFit()
                field.inputAccessoryView = toolbar
            }
        }
    }

    @objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(pandaAddressField.text ?? "", forKey: "pandaAddress")
    }
    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(pandaSoundOutput.rawValue, forKey: "pandaSoundOutput")
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "panda", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi { navigation.pushViewController(wifiPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "panda", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    // MARK: Root

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            let connection: [SettingsRow] = [
                .page(CWL("Wi-Fi 预设"), icon: ("list.bullet", .systemBlue), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() },
                .action(CWL("切换 Wi-Fi"), icon: ("wifi", .systemBlue)) { [unowned self] in self.openWiFiSwitcher() },
                .field(CWL("车机 IP（留空自动）"), pandaAddressField)
            ]
            return [
                SettingsSection(CWL("网络"), connection),
                SettingsSection("CarPlay", [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        "\(self.carResolutionText) · 30 FPS · 6M"
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { [unowned self] in
                        self.soundOutput == .carBluetooth ? CWL("车机蓝牙") : CWL("iPhone 输出")
                    }) { [unowned self] in self.soundPage() },
                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() },
                    .page(CWL("CarPlay 壁纸"), icon: ("photo.on.rectangle.angled", .systemPink), detail: { [unowned self] in
                        self.wallpaperSnapshot?.wallpaperStem ?? CWL("深色 / 浅色")
                    }) { [unowned self] in self.wallpaperPage() }
                ]),
                SettingsSection(CWL("后台运行"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › Panda」中打开「锁定时允许 CarPlay」。后台可用静音音频保活，也可按「画中画开启时机」使用画中画保持运行；后台运行会增加耗电。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", .systemPurple), keepAliveSwitch),
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ]),
                SettingsSection(CWL("诊断信息"), [
                    .page(CWL("日志"), icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() }
                ])
            ]
        }
    }

    // MARK: CarPlay 画面

    fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            [
                SettingsSection(CWL("熊猫车机"), footer: CWL("画面尺寸跟随车机上报值自动协商；图标大小按屏幕物理宽度（毫米）调整，只影响下一轮会话。"), [
                    .info(CWL("车机画面"), "\(carResolutionText) · H.264 · 目标 30 FPS · 6 Mbit/s")
                ]),
                SettingsSection(CWL("图标"), [.control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)])
            ]
        }
    }



    // MARK: 声音 / 车辆

    fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            // 画面走亿连链路，声音有两条路：车机蓝牙（A2DP）或 iPhone 自带输出。
            let choices: [SoundOutput] = [.carBluetooth, .phone]
            let rows = choices.map { output in
                var row = SettingsRow.action(output.title, icon: ((output == .carBluetooth ? "car.fill" : "iphone"), .systemOrange)) { [unowned self] in
                    guard !self.running else {
                        self.alert(CWL("请先停止 CarPlay"), CWL("停止后即可修改声音输出。"))
                        return
                    }
                    self.pandaSoundOutput = output
                    self.audioSettingChanged()
                }
                row.subtitle = { output.explanation }
                row.checked = { [unowned self] in self.soundOutput == output }
                return row
            }
            return [
                SettingsSection(footer: CWL("画面走亿连链路。选「车机蓝牙」时声音经 A2DP 从车机音响出（第一次用车机要先去系统设置 → 蓝牙配对车机）；选「由 iPhone 输出」时声音留在手机（扬声器或耳机）。"), rows),
                SettingsSection(footer: CWL("当前声音路由：") + audioRouteDescription, [
                    .control(CWL("选择耳机或扬声器"), icon: ("headphones", .systemOrange), audioRoutePicker)
                ])
            ]
        }
    }

    fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆名称与按钮")) { [unowned self] in
            var sections: [SettingsSection] = []
            sections.append(SettingsSection(footer: CWL("车辆名称显示在 iPhone 的 CarPlay 车辆列表中。"), [
                .field(CWL("车辆名称"), nameField, placeholder: "熊猫")
            ]))
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("car.side.fill", .systemTeal), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.contentMode = .scaleAspectFill
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", .systemBlue)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止 CarPlay 后可更换图标。") : CWL("图片会居中裁成正方形，下次启动 CarPlay 时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }

    // MARK: CarPlay 壁纸

    fileprivate func wallpaperPage() -> SettingsPageController {
        let controller = page(CWL("CarPlay 壁纸")) { [unowned self] in self.wallpaperSections() }
        controller.onAppear = { [unowned self] in
            // 每次进入都刷新一遍；保留旧快照，避免选图返回时 viewWillAppear 把正在写入的快照清空。
            self.loadWallpaperSnapshot()
        }
        return controller
    }

    private func wallpaperSections() -> [SettingsSection] {
        var sections: [SettingsSection] = []

        if let snapshot = wallpaperSnapshot, !snapshot.devices.isEmpty {
            let rows: [SettingsRow] = snapshot.devices.map { device in
                var row = SettingsRow.action(device.name) { [weak self] in
                    guard let self else { return }
                    self.wallpaperSelectedKey = device.key
                    UserDefaults.standard.set(device.key, forKey: Self.wallpaperPairingKey)
                    self.wallpaperSnapshot = nil
                    self.loadWallpaperSnapshot(forceRefresh: true)
                }
                row.checked = { [weak self] in self?.wallpaperSnapshot?.selectedKey == device.key }
                return row
            }
            sections.append(SettingsSection(CWL("CarPlay 设备"), rows))
        }

        if wallpaperLoading, wallpaperSnapshot == nil {
            sections.append(SettingsSection(CWL("正在读取壁纸…"), [.note(infoLabel(CWL("正在查找壁纸缓存并解码预览，请稍候…")))]))
        } else if let snapshot = wallpaperSnapshot {
            if let error = snapshot.error {
                sections.append(SettingsSection(CWL("当前壁纸"), [
                    .note(infoLabel(error)),
                    SettingsRow.action(CWL("重新读取")) { [weak self] in
                        self?.wallpaperSnapshot = nil
                        self?.loadWallpaperSnapshot(forceRefresh: true)
                    }
                ]))
            } else {
                let previewView = WallpaperPreviewStackView(
                    darkImage: snapshot.darkImage,
                    lightImage: snapshot.lightImage,
                    darkTitle: CWL("深色壁纸预览（点图更换）"),
                    lightTitle: CWL("浅色壁纸预览（点图更换）"),
                    onDarkTap: { [weak self] in self?.beginWallpaperPick(.dark) },
                    onLightTap: { [weak self] in self?.beginWallpaperPick(.light) }
                )
                let stem = snapshot.wallpaperStem ?? CWL("未知")
                let dirPath = snapshot.cacheDirectory?.path ?? CWL("未知")
                let metaLabel = infoLabel("Wallpaper name: \(stem)\nFile Path: \(dirPath)")
                metaLabel.font = .preferredFont(forTextStyle: .footnote)
                metaLabel.textColor = .secondaryLabel
                let editTitle = importingWallpaper ? CWL("正在写入壁纸…") : CWL("自定义壁纸…")
                let editRow = SettingsRow.action(editTitle, icon: ("photo.on.rectangle", .systemPink),
                                                detail: { [weak self] in
                                                    guard let self, self.importingWallpaper else { return nil }
                                                    return CWL("写入后会自动重启壁纸进程刷新")
                                                }) { [weak self] in
                    self?.chooseWallpaperLocation()
                }

                sections.append(SettingsSection(CWL("当前壁纸"), [
                    .view(previewView),
                    .view(metaLabel),
                    editRow
                ]))
            }
        }

        if wallpaperSnapshot == nil || wallpaperSnapshot?.error != nil {
            sections.append(SettingsSection([SettingsRow.action(CWL("重新读取")) { [weak self] in
                self?.loadWallpaperSnapshot(forceRefresh: true)
            }]))
        }

        let footer = CWL("点预览图或「自定义壁纸…」选择深色 / 浅色 / 同时更换，也可直接点自定义按钮再选模式。写入约 0.5 秒后重启壁纸进程刷新画面，不会断开当前 CarPlay 连接；仅 TrollStore 特权签名安装的 Panda 可以生效。")
        sections.append(SettingsSection(footer: footer, []))
        return sections
    }

    private func infoLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.numberOfLines = 0
        return label
    }

    private func loadWallpaperSnapshot(forceRefresh: Bool = false) {
        guard !wallpaperLoading else { return }
        wallpaperLoading = true
        // 只有用户主动点击过设备行才读持久化 key；默认选 allKeys 第一项（对齐 AirWall sele_state=0），不再自动把默认 key 写入 UserDefaults。
        let selected = wallpaperSelectedKey
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snapshot = CarPlayWallpaperService.snapshot(selectedKey: selected, forceDirectoryRefresh: forceRefresh)
            DispatchQueue.main.async {
                guard let self else { return }
                self.wallpaperLoading = false
                self.wallpaperSnapshot = snapshot
                self.wallpaperSelectedKey = snapshot.selectedKey
                self.reloadVisibleSettings()
            }
        }
    }

    private func chooseWallpaperLocation() {
        guard !importingWallpaper else { return }
        if let snapshot = wallpaperSnapshot, snapshot.error != nil {
            alert(CWL("暂时不能换壁纸"), snapshot.error ?? CWL("壁纸缓存未就绪，请点重新读取。"))
            return
        }
        let sheet = UIAlertController(title: CWL("更换 CarPlay 壁纸"), message: CWL("选择要写入深色、浅色还是同时更换"), preferredStyle: .actionSheet)
        let modes: [(String, CarPlayWallpaperService.Mode)] = [
            (CWL("设置深色壁纸"), .dark),
            (CWL("设置浅色壁纸"), .light),
            (CWL("同时设置深色和浅色"), .both)
        ]
        for (title, mode) in modes {
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.beginWallpaperPick(mode)
            })
        }
        sheet.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        (settingsNavigation ?? self).present(sheet, animated: true)
    }

    private func beginWallpaperPick(_ mode: CarPlayWallpaperService.Mode) {
        guard !importingWallpaper else { return }
        if wallpaperSnapshot?.error != nil || wallpaperSnapshot?.cacheDirectory == nil || wallpaperSnapshot?.wallpaperStem == nil {
            alert(CWL("暂时不能换壁纸"), wallpaperSnapshot?.error ?? CWL("壁纸缓存未就绪，请点重新读取。"))
            return
        }
        let config = PHPickerConfiguration(photoLibrary: .shared())
        var configMutable = config
        configMutable.selectionLimit = 1
        configMutable.filter = .images
        let picker = PHPickerViewController(configuration: configMutable)
        picker.delegate = self
        pendingWallpaperMode = mode
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func importWallpaper(from provider: NSItemProvider, typeIdentifier: String, mode: CarPlayWallpaperService.Mode) {
        guard !importingWallpaper else { return }
        guard let snapshot = wallpaperSnapshot else { return }
        importingWallpaper = true
        reloadVisibleSettings()

        provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] data, _ in
            guard let self, let data, let image = UIImage(data: data) else {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.importingWallpaper = false
                    self.reloadVisibleSettings()
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                }
                return
            }

            // 写入与进程重启放在后台线程，避免主线程卡死；对齐 AirWall：0.5 秒后重启壁纸进程再刷新预览。
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = CarPlayWallpaperService.apply(image: image, mode: mode, snapshot: snapshot)
                switch result {
                case .failure(let error):
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.importingWallpaper = false
                        self.reloadVisibleSettings()
                        self.alert(CWL("更换壁纸失败"), error.localizedDescription)
                    }
                case .success:
                    Thread.sleep(forTimeInterval: 0.5)
                    CarPlayWallpaperService.restartWallpaperService()
                    // 给 CarPlayWallpaper 一点时间完成壁纸重新解码落盘，再读最新 .cpbitmap 预览
                    Thread.sleep(forTimeInterval: 1.0)
                    let refreshed = CarPlayWallpaperService.snapshot(selectedKey: snapshot.selectedKey, forceDirectoryRefresh: false)
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.importingWallpaper = false
                        self.wallpaperSnapshot = refreshed
                        self.reloadVisibleSettings()
                        self.alert(CWL("壁纸已更换"), CWL("壁纸画面与预览已刷新（CarPlay 连接未中断）。"))
                    }
                }
            }
        }
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        pendingWallpaperMode = nil
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        // loadFileRepresentation 的临时文件只在回调内有效；在此同步开启安全作用域并用 UIImage 解码
        // （自动处理 EXIF 方向、HEIC/P3 转 sRGB），再画进 8-bit RGB 不透明上下文。
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let image = UIImage(contentsOfFile: url.path), image.size.width > 0, image.size.height > 0 else { return nil }
        return squareOpaqueIconPNG(image: image)
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running   // 等待 Wi-Fi 地址时也允许改设置：之前一等待就把整页锁死，预设网络根本设不了
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""; passwordField.text = ""; channelField.text = "36"
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 与网络")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if editable {
                // 直接读手机当前连的 Wi-Fi：名字填进下面的字段，本机存过的密码一起带出来。
                current.append(.action(CWL("读取当前 Wi-Fi"), icon: ("wifi", .systemBlue)) { [unowned self] in
                    self.readCurrentWiFi()
                })
            }
            if editable {
                current.append(.action(CWL("扫描车机二维码添加网络"), icon: ("qrcode.viewfinder", .systemTeal)) { [unowned self] in
                    guard !self.running else { return }
                    self.scanWiFiQRCode()
                })
            }
            let fields: [SettingsRow] = [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .control(CWL("检测到车机热点自动连接"), icon: ("wifi.router", .systemTeal), hotspotAutoStartSwitch),
                .field(CWL("兼容信道"), channelField, placeholder: "36")
            ]
            var sections: [SettingsSection] = []
            if !current.isEmpty { sections.append(SettingsSection(current)) }
            sections.append(SettingsSection(footer: editingLockedFooter ?? CWL("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。"), fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// 当前最上层的可呈现控制器（设置是以 modal 的方式盖在首页上的）。
    private var topMostPresenter: UIViewController {
        var top: UIViewController = settingsNavigation ?? self
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    /// 扫车机屏幕上的配网二维码，读出 Wi-Fi 名称/密码/信道并保存成预设。
    private func scanWiFiQRCode() {
        view.endEditing(true)
        let scanner = WiFiQRScannerController()
        scanner.onCode = { [weak self] payload in
            guard let self else { return }
            self.ssidField.text = payload.ssid
            self.passwordField.text = payload.password
            self.openNetworkSwitch.isOn = payload.isOpen
            if let channel = payload.channel { self.channelField.text = String(channel) }
            guard self.saveCurrentWiFiPreset() else {
                let reason = self.passwordStatus.text ?? CWL("无法保存这个网络。")
                self.alert(CWL("二维码已识别，网络未保存"), reason)
                return
            }
            self.refreshNetworkSummary()
            self.log(CWL("已通过车机二维码保存 Wi-Fi 预设：{1}", [String(describing: payload.ssid)]))
            self.alert(CWL("已添加网络「\(payload.ssid)」"),
                       CWL("密码已保存。请到 iPhone「设置 › 无线局域网」连接这个网络，再回 Panda 启动 CarPlay。"))
        }
        let nav = UINavigationController(rootViewController: scanner)
        nav.modalPresentationStyle = .fullScreen
        topMostPresenter.present(nav, animated: true)
    }

    /// Select, edit or remove a saved Wi-Fi preset.
    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running   // 等待 Wi-Fi 地址时也允许改设置：之前一等待就把整页锁死，预设网络根本设不了
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) }
                ] : [])]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([
                    .page(CWL("编辑当前预设"), icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }
                ]))
            }
            return sections
        }
    }

    // MARK: 输出方式


















    // MARK: 日志 / 实验 / 关于

    fileprivate func logPage() -> SettingsPageController {
        let controller = page(CWL("日志")) { [unowned self] in
            [
                SettingsSection(footer: CWL("最近 2000 条 + 关键事件与崩溃记录，不含 Wi-Fi 密码和 MFi 私钥。"), [.view(logView)]),
                SettingsSection([.action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                    self.copyLog()
                }, .action(CWL("分享日志"), icon: ("square.and.arrow.up", .systemIndigo), detail: { CWL("导出 txt 直接发微信") }) { [unowned self] in
                    self.shareLog()
                }]),
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in self.refreshLogView() }
        return controller
    }





}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        settingsDismissed()
    }
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let wallpaperMode = pendingWallpaperMode
        pendingWallpaperMode = nil
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            if let wallpaperMode {
                self.importWallpaper(from: provider, typeIdentifier: identifier, mode: wallpaperMode)
            } else {
                self.importVehicleIcon(from: provider, typeIdentifier: identifier)
            }
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}

/// 壁纸页深色 / 浅色真实壁纸预览组件：圆角无白边，两张图上下排布，点图可直接更换对应模式。
private final class WallpaperPreviewStackView: UIView {
    private let darkView = UIImageView()
    private let lightView = UIImageView()
    private let onDarkTap: () -> Void
    private let onLightTap: () -> Void

    init(darkImage: UIImage?, lightImage: UIImage?, darkTitle: String, lightTitle: String,
         onDarkTap: @escaping () -> Void, onLightTap: @escaping () -> Void) {
        self.onDarkTap = onDarkTap
        self.onLightTap = onLightTap
        super.init(frame: .zero)
        backgroundColor = .clear

        let column = UIStackView()
        column.axis = .vertical
        column.spacing = 12
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])

        column.addArrangedSubview(makeItem(title: darkTitle, image: darkImage, symbolName: "moon.fill", target: darkView, action: #selector(darkTapped)))
        column.addArrangedSubview(makeItem(title: lightTitle, image: lightImage, symbolName: "sun.max.fill", target: lightView, action: #selector(lightTapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func makeItem(title: String, image: UIImage?, symbolName: String, target: UIImageView, action: Selector) -> UIView {
        let wrap = UIView()
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .secondaryLabel
        label.text = title

        target.image = image ?? UIImage(systemName: symbolName)
        target.contentMode = image == nil ? .center : .scaleAspectFill
        target.tintColor = .secondaryLabel
        target.backgroundColor = .secondarySystemBackground
        target.layer.cornerRadius = 8
        target.layer.masksToBounds = true
        target.isUserInteractionEnabled = true
        target.addGestureRecognizer(UITapGestureRecognizer(target: self, action: action))
        target.heightAnchor.constraint(equalTo: target.widthAnchor, multiplier: 496.0 / 1024.0).isActive = true

        let stack = UIStackView(arrangedSubviews: [label, target])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            stack.topAnchor.constraint(equalTo: wrap.topAnchor),
            stack.bottomAnchor.constraint(equalTo: wrap.bottomAnchor)
        ])
        return wrap
    }

    @objc private func darkTapped() { onDarkTap() }
    @objc private func lightTapped() { onLightTap() }
}
