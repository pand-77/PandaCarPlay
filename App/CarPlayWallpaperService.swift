import UIKit
import Darwin
import ObjectiveC

/// 读取 iPhone 系统 CarPlay 壁纸缓存并写入自选壁纸。
/// 逻辑对齐 AirWall v1.5：定位 com.apple.CarPlayApp.wallpaper-images，
/// 从 com.apple.carplay.plist 的 pairings 取当前壁纸标识，
/// 用 UIImage 私有的 writeToCPBitmapFile:flags: 写 -Dark / -Light.cpbitmap，
/// 最后结束 CarPlayWallpaper 进程让它重新加载缓存。
/// 需要 TrollStore / 特权签名携带的文件系统与容器 entitlements；普通沙箱签名读不到系统目录。
enum CarPlayWallpaperService {
    enum Mode {
        case dark
        case light
        case both

        var title: String {
            switch self {
            case .dark: return CWL("深色壁纸")
            case .light: return CWL("浅色壁纸")
            case .both: return CWL("深色和浅色壁纸")
            }
        }

        var suffixes: [String] {
            switch self {
            case .dark: return ["-Dark"]
            case .light: return ["-Light"]
            case .both: return ["-Dark", "-Light"]
            }
        }
    }

    struct Device {
        let key: String
        let name: String
        let wallpaperIdentifier: String?
    }

    struct Snapshot {
        let devices: [Device]
        let selectedKey: String?
        let cacheDirectory: URL?
        let wallpaperStem: String?
        let error: String?

        var canEdit: Bool { error == nil && cacheDirectory != nil && wallpaperStem != nil }
    }

    enum EditError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    private static let preferencesPath = "/var/mobile/Library/Preferences/com.apple.carplay.plist"
    private static let applicationsPath = "/var/mobile/Containers/Data/Application"
    private static let wallpaperDirectoryName = "com.apple.CarPlayApp.wallpaper-images"

    private static let coreUILoaded: Bool = {
        dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW) != nil
    }()

    // MARK: - Read state

    static func snapshot(selectedKey: String?) -> Snapshot {
        let fm = FileManager.default
        guard fm.fileExists(atPath: preferencesPath),
              let root = NSDictionary(contentsOfFile: preferencesPath) as? [String: Any],
              let pairings = root["pairings"] as? [String: Any], !pairings.isEmpty else {
            return Snapshot(devices: [], selectedKey: nil, cacheDirectory: nil, wallpaperStem: nil,
                            error: CWL("读不到 CarPlay 配对信息。请先在系统 CarPlay 里连接过车机，并确认 Panda 是由 TrollStore 特权签名安装的。"))
        }

        let devices: [Device] = pairings.keys.sorted().compactMap { key in
            guard let info = pairings[key] as? [String: Any] else { return nil }
            let displayName = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(key.prefix(8))
            var identifier = info["wallpaperIdentifierUserPreference"] as? String
            if identifier == nil || identifier?.isEmpty == true {
                identifier = info["previousWallpaperIdentifierUserPreference"] as? String
            }
            return Device(key: key, name: displayName, wallpaperIdentifier: identifier)
        }
        guard !devices.isEmpty else {
            return Snapshot(devices: [], selectedKey: nil, cacheDirectory: nil, wallpaperStem: nil,
                            error: CWL("CarPlay 配对信息里没有可用的设备记录。"))
        }

        let chosen = devices.first { $0.key == selectedKey } ?? devices[0]
        let directoryResult = findWallpaperDirectory()
        guard let directory = directoryResult.directory else {
            return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: nil, wallpaperStem: nil,
                            error: directoryResult.error)
        }
        guard let identifier = chosen.wallpaperIdentifier, !identifier.isEmpty else {
            return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: directory, wallpaperStem: nil,
                            error: CWL("当前 CarPlay 设备还没有可用的壁纸标识。请先在系统 CarPlay 设置里选择一次壁纸后再试。"))
        }
        guard let stem = resolveWallpaperStem(identifier: identifier, directory: directory) else {
            return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: directory, wallpaperStem: nil,
                            error: CWL("识别不到当前 CarPlay 壁纸的文件名。请先在系统 CarPlay 设置里重新选择一次壁纸。"))
        }
        return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: directory,
                        wallpaperStem: stem, error: nil)
    }

    private static func findWallpaperDirectory() -> (directory: URL?, error: String?) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: applicationsPath, isDirectory: &isDirectory), isDirectory.boolValue,
              let containers = try? fm.contentsOfDirectory(atPath: applicationsPath) else {
            return (nil, CWL("找不到或无权读取 CarPlay 壁纸缓存目录。此功能需要带 TrollStore 特权 entitlements 的签名安装，并先在系统 CarPlay 设置里选择过壁纸。"))
        }

        let likelySubpaths = [
            "Library/Caches/\(wallpaperDirectoryName)",
            "Library/Application Support/\(wallpaperDirectoryName)",
            "Library/\(wallpaperDirectoryName)",
            "Documents/\(wallpaperDirectoryName)",
            "tmp/\(wallpaperDirectoryName)"
        ]
        for container in containers {
            let base = applicationsPath + "/" + container
            for relative in likelySubpaths {
                let path = base + "/" + relative
                var flag: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &flag), flag.boolValue {
                    return usableDirectory(URL(fileURLWithPath: path, isDirectory: true))
                }
            }
        }

        // 系统版本的缓存目录位置不固定时，按 AirWall 的方式递归找一次。
        for container in containers {
            let base = applicationsPath + "/" + container
            guard let enumerator = fm.enumerator(atPath: base) else { continue }
            while let relative = enumerator.nextObject() as? String {
                guard relative.contains(wallpaperDirectoryName) else { continue }
                let path = base + "/" + relative
                var flag: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &flag), flag.boolValue {
                    return usableDirectory(URL(fileURLWithPath: path, isDirectory: true))
                }
            }
        }
        return (nil, CWL("没找到 CarPlay 壁纸缓存目录（com.apple.CarPlayApp.wallpaper-images）。请先在系统 CarPlay 设置里选择一次壁纸，再回来重试。"))
    }

    private static func usableDirectory(_ url: URL) -> (directory: URL?, error: String?) {
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            return (nil, CWL("没有写入 CarPlay 壁纸缓存的权限。请确认 Panda 是由 TrollStore 特权签名安装的。"))
        }
        return (url, nil)
    }

    /// 从系统当前壁纸标识推出 cpbitmap 的基础文件名；先用真实文件校验候选，兼容不同 iOS 的命名差异。
    private static func resolveWallpaperStem(identifier: String, directory: URL) -> String? {
        var candidates: [String] = []

        func append(_ value: String?) {
            guard let value, !value.isEmpty, !value.contains("/"),
                  value != ".", value != "..", !candidates.contains(value) else { return }
            candidates.append(value)
        }

        // AirWall v1.5 的原算法：取 "CAR" 后的片段，再取 "Dynamic" 前的片段。
        if let afterCAR = identifier.components(separatedBy: "CAR").dropFirst().first {
            let stem = afterCAR.components(separatedBy: "Dynamic").first ?? afterCAR
            append(stem)
            append(afterCAR)
        }
        append(identifier)
        if identifier.hasPrefix("CAR") {
            append("CAR")
            let stripped = String(identifier.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            append(stripped)
        }

        let fm = FileManager.default
        for candidate in candidates {
            let dark = directory.appendingPathComponent(candidate + "-Dark.cpbitmap").path
            let light = directory.appendingPathComponent(candidate + "-Light.cpbitmap").path
            if fm.fileExists(atPath: dark) || fm.fileExists(atPath: light) {
                return candidate
            }
        }
        return candidates.first
    }

    // MARK: - Write wallpaper

    static func apply(image: UIImage, mode: Mode, snapshot: Snapshot) -> Result<[URL], EditError> {
        guard let directory = snapshot.cacheDirectory, let stem = snapshot.wallpaperStem, snapshot.error == nil else {
            return .failure(.message(snapshot.error ?? CWL("当前没有可写入的 CarPlay 壁纸缓存。")))
        }
        _ = coreUILoaded
        let selector = NSSelectorFromString("writeToCPBitmapFile:flags:")
        guard class_getInstanceMethod(UIImage.self, selector) != nil else {
            return .failure(.message(CWL("当前系统不支持 CarPlay 壁纸写入接口（writeToCPBitmapFile:flags:）。")))
        }

        let prepared = uprightImage(image)
        var written: [URL] = []
        for suffix in mode.suffixes {
            let url = directory.appendingPathComponent(stem + suffix + ".cpbitmap")
            guard writeCPBitmap(prepared, to: url, selector: selector) else {
                return .failure(.message(CWL("写入壁纸文件失败：{1}", [url.lastPathComponent])))
            }
            let attributes: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                return .failure(.message(CWL("壁纸文件写入后为空：{1}", [url.lastPathComponent])))
            }
            written.append(url)
        }
        return .success(written)
    }

    private static func writeCPBitmap(_ image: UIImage, to url: URL, selector: Selector) -> Bool {
        guard let method = class_getInstanceMethod(UIImage.self, selector) else { return false }
        typealias Writer = @convention(c) (AnyObject, Selector, NSString, Int32) -> Void
        let implementation = method_getImplementation(method)
        let writer = unsafeBitCast(implementation, to: Writer.self)
        writer(image, selector, url.path as NSString, 1)
        return true
    }

    /// PHPicker 取到的是原始文件，可能带 EXIF 旋转；先画正，避免写入的壁纸横着。
    private static func uprightImage(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    // MARK: - Restart wallpaper process

    /// 精确对齐 AirWall 的 killall("CarPlayWallpaper")：
    /// 遍历进程 → KERN_PROCARGS2(49) 读完整可执行路径 → lastPathComponent 精确等于 CarPlayWallpaper → kill(pid, SIGTERM 15)。
    /// 不动 CarPlay / SpringBoard，因此运行中的 CarPlay 会话不会断。
    static func restartWallpaperService() {
        let target = "CarPlayWallpaper"
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let mibCount = u_int(mib.count)
        var size = 0
        guard sysctl(&mib, mibCount, nil, &size, nil, 0) == 0, size > 0 else { return }
        let stride = MemoryLayout<kinfo_proc>.stride
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 8)
        let ok = processes.withUnsafeMutableBytes { buffer -> Bool in
            size = buffer.count
            return sysctl(&mib, mibCount, buffer.baseAddress, &size, nil, 0) == 0
        }
        guard ok else { return }
        for index in 0..<min(processes.count, size / stride) {
            let pid = processes[index].kp_proc.p_pid
            guard pid > 0, pid != getpid() else { continue }
            var argsMib: [Int32] = [CTL_KERN, 49, pid] // 49 = KERN_PROCARGS2
            let argsMibCount = u_int(argsMib.count)
            var buffer = [CChar](repeating: 0, count: 4096)
            var bufferSize = buffer.count
            let path: String? = buffer.withUnsafeMutableBytes { raw -> String? in
                guard sysctl(&argsMib, argsMibCount, raw.baseAddress, &bufferSize, nil, 0) == 0,
                      bufferSize > 4, let base = raw.baseAddress else { return nil }
                // 前 4 字节是 int argc，随后是以 0 结尾的可执行文件完整路径。
                return String(cString: base.advanced(by: 4).assumingMemoryBound(to: CChar.self))
            }
            guard let path, (path as NSString).lastPathComponent == target else { continue }
            _ = kill(pid, SIGTERM)
        }
    }
}
