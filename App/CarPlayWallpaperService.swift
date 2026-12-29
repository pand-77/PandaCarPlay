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
        let darkImage: UIImage?
        let lightImage: UIImage?
        let error: String?
    }

    enum EditError: Error, LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self {
            case .message(let text): return text
            }
        }
    }

    private static let directoryCacheKey = "pandaWallpaperFullCachePath"

    private static let privateFrameworks = [
        "/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI",
        "/System/Library/PrivateFrameworks/AppSupport.framework/AppSupport"
    ]

    private static let coreUILoaded: Bool = {
        for path in privateFrameworks {
            if dlopen(path, RTLD_NOW) != nil { return true }
        }
        return false
    }()

    /// AirWall 的 imageFromCPBitmap: 完全复刻：
    /// NSData(dataWithContentsOfFile:) -> AppSupport 的 CPBitmapCreateImagesFromData(data, NULL, 1, NULL) -> 数组第 0 个 CGImage -> UIImage。
    static func imageFromCPBitmap(at path: String) -> UIImage? {
        guard FileManager.default.fileExists(atPath: path),
              let data = NSData(contentsOfFile: path), data.length > 0 else { return nil }
        _ = coreUILoaded
        let handle = dlopen("/System/Library/PrivateFrameworks/AppSupport.framework/AppSupport", RTLD_NOW)
        let sym = dlsym(handle, "CPBitmapCreateImagesFromData") ?? dlsym(nil, "CPBitmapCreateImagesFromData")
        guard let sym else { return nil }
        typealias Creator = @convention(c) (CFData, UnsafeMutableRawPointer?, UInt, UnsafeMutableRawPointer?) -> OpaquePointer?
        let creator = unsafeBitCast(sym, to: Creator.self)
        guard let rawArray = creator(data as CFData, nil, 1, nil) else { return nil }
        // CPBitmapCreateImagesFromData 遵循 CoreFoundation Create 规则（+1），用 takeRetainedValue 交由 ARC 平衡释放。
        let array = Unmanaged<CFArray>.fromOpaque(UnsafeRawPointer(rawArray)).takeRetainedValue()
        guard CFArrayGetCount(array) > 0,
              let valuePointer = CFArrayGetValueAtIndex(array, 0) else { return nil }
        let cgImage = Unmanaged<CGImage>.fromOpaque(valuePointer).takeUnretainedValue()
        return UIImage(cgImage: cgImage)
    }

    static func snapshot(selectedKey: String?, forceDirectoryRefresh: Bool = false) -> Snapshot {
        let pairings = readPairings()
        // 与 AirWall 一致使用 NSDictionary.allKeys 原始顺序（不做 sorted），默认第一项（AirWall sele_state 默认 0）。
        let keys = pairings.allKeys.compactMap { $0 as? String }
        let devices: [Device] = keys.map { key in
            let info = pairings.object(forKey: key) as? [String: Any]
            let displayName = (info?["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key
            return Device(key: key, name: displayName, wallpaperIdentifier: info?["wallpaperIdentifierUserPreference"] as? String)
        }

        guard !devices.isEmpty else {
            return Snapshot(devices: [], selectedKey: nil, cacheDirectory: nil, wallpaperStem: nil,
                            darkImage: nil, lightImage: nil,
                            error: CWL("读不到 CarPlay 配对信息。请先在系统 CarPlay 里连接过车机，并确认 Panda 是由 TrollStore 特权签名安装的。"))
        }

        let chosen = devices.first { $0.key == selectedKey } ?? devices[0]

        guard let directory = findWallpaperDirectory(forceRefresh: forceDirectoryRefresh) else {
            return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: nil, wallpaperStem: chosen.wallpaperIdentifier,
                            darkImage: nil, lightImage: nil,
                            error: CWL("没找到 CarPlay 壁纸缓存目录（com.apple.CarPlayApp.wallpaper-images）。请先在系统 CarPlay 设置里选择一次壁纸，再回来重试。"))
        }

        guard let identifier = chosen.wallpaperIdentifier, !identifier.isEmpty else {
            return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: directory, wallpaperStem: nil,
                            darkImage: nil, lightImage: nil,
                            error: CWL("该车机配对项里还没有壁纸标识（wallpaperIdentifierUserPreference）。请先在 iPhone 系统「设置 › CarPlay › 壁纸」里选一次系统壁纸，再回来。"))
        }

        // AirWall 直接使用完整 identifier 拼 <dir>/<identifier>-Dark/Light.cpbitmap；候选名仅作系统命名差异兜底。
        let stem = resolveWallpaperStem(identifier: identifier, directory: directory) ?? identifier
        let dark = imageFromCPBitmap(at: directory.appendingPathComponent(stem + "-Dark.cpbitmap").path)
        let light = imageFromCPBitmap(at: directory.appendingPathComponent(stem + "-Light.cpbitmap").path)
        return Snapshot(devices: devices, selectedKey: chosen.key, cacheDirectory: directory, wallpaperStem: stem,
                        darkImage: dark, lightImage: light, error: nil)
    }

    private static func readPairings() -> NSDictionary {
        let fm = FileManager.default
        let candidates = [
            "/var/mobile/Library/Preferences/com.apple.carplay.plist",
            "/var/mobile/Library/com.apple.carplay/com.apple.carplay.plist"
        ]
        for path in candidates where fm.fileExists(atPath: path) {
            if let root = NSDictionary(contentsOfFile: path),
               let pairings = root.object(forKey: "pairings") as? NSDictionary {
                return pairings
            }
        }
        return NSDictionary()
    }

    /// 查找系统 CarPlay 壁纸缓存目录。优先 MappedImageCache 路径，缓存复用，递归兜底按 AirWall enumerator 方式。
    private static func findWallpaperDirectory(forceRefresh: Bool = false) -> URL? {
        let fm = FileManager.default
        let applicationsPath = "/var/mobile/Containers/Data/Application"
        let wallpaperDirectoryName = "com.apple.CarPlayApp.wallpaper-images"

        func directoryObject(_ path: String) -> URL? {
            var flag: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &flag), flag.boolValue else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }

        func countBitmaps(_ url: URL) -> Int {
            let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            return names.filter { $0.hasSuffix(".cpbitmap") }.count
        }

        if !forceRefresh, let cached = UserDefaults.standard.string(forKey: directoryCacheKey),
           let url = directoryObject(cached), countBitmaps(url) > 0 {
            return url
        }

        let likelySubpaths = [
            "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images",
            "Library/Caches/com.apple.CarPlayApp.wallpaper-images",
            "Library/Application Support/com.apple.CarPlayApp.wallpaper-images"
        ]

        guard let containers = try? fm.contentsOfDirectory(atPath: applicationsPath) else { return nil }

        // 第一轮：已知的精确子路径（含 AirWall 实际使用的 MappedImageCache）。
        for container in containers {
            let base = applicationsPath + "/" + container
            for sub in likelySubpaths {
                if let url = directoryObject(base + "/" + sub), countBitmaps(url) > 0 {
                    UserDefaults.standard.set(url.path, forKey: directoryCacheKey)
                    return url
                }
            }
        }

        // 第二轮：与 AirWall 相同递归枚举整个 Application 目录，收集所有匹配项，优先含 .cpbitmap 的那个。
        var matches: [URL] = []
        for container in containers {
            let base = applicationsPath + "/" + container
            guard let enumerator = fm.enumerator(atPath: base) else { continue }
            while let relative = enumerator.nextObject() as? String {
                guard relative.contains(wallpaperDirectoryName), !relative.contains(".SBIndex") else { continue }
                let path = base + "/" + relative
                // 找到目录后不再深入其内部文件列表
                if let url = directoryObject(path) {
                    matches.append(url)
                    enumerator.skipDescendants()
                }
            }
        }
        if let best = matches.sorted(by: { countBitmaps($0) > countBitmaps($1) }).first, countBitmaps(best) > 0 {
            UserDefaults.standard.set(best.path, forKey: directoryCacheKey)
            return best
        }
        if let first = matches.first {
            UserDefaults.standard.set(first.path, forKey: directoryCacheKey)
            return first
        }
        return nil
    }

    /// 文件名基础名：AirWall 直接拼 identifier（如 CARWallpaperSolidBlack-Dark.cpbitmap）；若系统确实不存在再用候选名兜底。
    private static func resolveWallpaperStem(identifier: String, directory: URL) -> String? {
        var candidates: [String] = []
        func append(_ value: String?) {
            guard let value, !value.isEmpty, !value.contains("/"),
                  value != ".", value != "..", !candidates.contains(value) else { return }
            candidates.append(value)
        }
        append(identifier)
        if let afterCAR = identifier.components(separatedBy: "CAR").dropFirst().first {
            append(afterCAR)
            append(afterCAR.components(separatedBy: "Dynamic").first)
        }
        let fm = FileManager.default
        for candidate in candidates {
            let dark = directory.appendingPathComponent(candidate + "-Dark.cpbitmap").path
            let light = directory.appendingPathComponent(candidate + "-Light.cpbitmap").path
            if fm.fileExists(atPath: dark) || fm.fileExists(atPath: light) {
                return candidate
            }
        }
        return identifier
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
            writeCPBitmap(prepared, to: url, selector: selector)
            let attributes: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0 else {
                return .failure(.message(CWL("壁纸文件写入后为空：{1}。请确认 Panda 由 TrollStore 特权签名安装且已选系统壁纸。", [url.lastPathComponent])))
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
