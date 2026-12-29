#!/usr/bin/env python3
"""CI 构建前处理：固化 iOS 16 兼容断言、1.5 原版图标/名称、尺寸与无关代码清理核查。"""
import hashlib
import json
import os
import plistlib
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def read(rel):
    with open(os.path.join(ROOT, rel), encoding="utf-8") as f:
        return f.read()


def write(rel, text):
    with open(os.path.join(ROOT, rel), "w", encoding="utf-8") as f:
        f.write(text)


# 1) 与熊猫连接无关的源文件已删除；CI 再兜底确保它们不会回到编译列表
REMOVED = (
    "App/AdminCenter.swift", "App/PandaEasyConn.swift", "App/AppReleaseService.swift",
    "App/AppReleaseViews.swift", "App/GlassUI.swift", "App/PandaTheme.swift",
    "App/BrowserReceiverPage.swift", "App/VideoOutputServer.swift", "App/LocalTLSIdentity.swift",
    "App/HTTPSConfiguration.swift", "App/FragmentedMP4.swift", "App/BluetoothProbe.swift",
    "App/BLEBootstrap.swift", "App/CarPlayControlBrowser.swift", "App/AudioRoutePanel.swift",
    "App/AudioTone.swift", "App/CarScreenStore.swift", "App/Localization/Receiver.en.html",
    "App/TailingDisplayProfile.swift",
)
for rel in REMOVED:
    p = os.path.join(ROOT, rel)
    if os.path.exists(p):
        os.remove(p)

pbx = read("TDSCarKit.xcodeproj/project.pbxproj")
for name in ("AdminCenter", "PandaEasyConn", "AppRelease", "GlassUI", "PandaTheme",
             "BrowserReceiverPage", "VideoOutputServer", "LocalTLSIdentity", "HTTPSConfiguration",
             "FragmentedMP4", "BluetoothProbe", "BLEBootstrap", "CarPlayControlBrowser",
             "AudioRoutePanel", "AudioTone", "CarScreenStore", "TailingDisplayProfile"):
    assert name not in pbx, f"无关文件仍在工程编译列表: {name}"
assert "Receiver.en.html" not in pbx, "浏览器接收页缓存仍在工程资源列表"
assert "com.guodutongxun.panda" not in pbx, "旧 Bundle ID 未清理"
assert pbx.count("com.hanlinzhou.PandaTest") >= 2, "Bundle ID 未正确替换"

# 2) 名称与 1.5 对齐：Panda
info_path = os.path.join(ROOT, "App/Info.plist")
with open(info_path, "rb") as f:
    info = plistlib.load(f)
info["CFBundleDisplayName"] = "Panda"
info["CFBundleName"] = "Panda"
# 版本从 1.0 开始，每构建一次 +0.1（1.0, 1.1 ... 1.9, 2.0 ...）。
# Codemagic 每次构建导出按 workflow 递增的 BUILD_NUMBER；若 workflow 历史计数不为 1，可用 PANDA_VERSION_OFFSET 校准。
import re as _re
if os.environ.get("PANDA_BUILD_SEQUENCE"):
    seq = max(1, int(os.environ["PANDA_BUILD_SEQUENCE"]))
else:
    # Codemagic YAML 工作流用 PROJECT_BUILD_NUMBER（对应项目构建序号），兼容非 YAML 的 BUILD_NUMBER
    raw_bn = os.environ.get("PROJECT_BUILD_NUMBER") or os.environ.get("BUILD_NUMBER") or "1"
    bn = int(raw_bn) if str(raw_bn).strip().isdigit() else 1
    off_raw = os.environ.get("PANDA_VERSION_OFFSET") or "3"
    off = int(off_raw) if str(off_raw).strip().lstrip("-").isdigit() else 0
    seq = max(1, bn - off)
short_ver = f"{1 + (seq - 1) // 10}.{(seq - 1) % 10}"
assert _re.fullmatch(r"\d+\.\d+", short_ver), f"非法版本号: {short_ver}"
info["CFBundleShortVersionString"] = short_ver
info["CFBundleVersion"] = str(seq)
print(f"Version set: short={short_ver}, build={seq}")
with open(os.path.join(ROOT, "version-info.txt"), "w") as vf:
    vf.write(f"PROJECT_BUILD_NUMBER={os.environ.get('PROJECT_BUILD_NUMBER')}\nBUILD_NUMBER={os.environ.get('BUILD_NUMBER')}\nseq={seq}\nshort={short_ver}\n")
with open(info_path, "wb") as f:
    plistlib.dump(info, f)

# 3) 图标直接用咱们 1.5（a44293b）原版 AppIcon.png，带 SHA256 校验与 Contents.json
ICON_URL = "https://raw.githubusercontent.com/pand-77/CarWithin-1.0.10-ios16/a44293b/src/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
ICON_SHA256 = "0a637b141f8e4b6a143dbe1e16d98d5066c6890496085266c04f7a2f3da90b81"
icon_dir = os.path.join(ROOT, "App/Assets.xcassets/AppIcon.appiconset")
icon_path = os.path.join(icon_dir, "AppIcon.png")

need_download = True
if os.path.exists(icon_path):
    with open(icon_path, "rb") as f:
        if hashlib.sha256(f.read()).hexdigest() == ICON_SHA256:
            need_download = False

if need_download:
    last_err = None
    for attempt in range(3):
        try:
            req = urllib.request.Request(ICON_URL, headers={"User-Agent": "Codemagic"})
            with urllib.request.urlopen(req, timeout=60) as resp:
                data = resp.read()
            if hashlib.sha256(data).hexdigest() == ICON_SHA256:
                with open(icon_path, "wb") as f:
                    f.write(data)
                break
            last_err = RuntimeError("SHA256 mismatch: " + hashlib.sha256(data).hexdigest())
        except Exception as exc:
            last_err = exc
        time.sleep(2)
    else:
        raise last_err if last_err else RuntimeError("icon download failed")

with open(icon_path, "rb") as f:
    assert hashlib.sha256(f.read()).hexdigest() == ICON_SHA256, "AppIcon.png 哈希不符"
assert not os.path.exists(os.path.join(icon_dir, "AppIcon-dark.png")), "AppIcon-dark.png 未删除"
print("AppIcon.png verified (1.5 original, sha256 matched).")

# 4) 关键改动静态断言（防止补丁被覆盖或漏合）
nr = read("App/NativeReceiver.swift")
assert "iOS 16 行为" in nr, "iOS16 auth-setup 兼容补丁缺失"
assert "TouchPoint(id: slot, x: x, y: y)" in nr, "触控槽位未透传"
assert "pandaEasy" not in nr, "NativeReceiver 仍残留 PandaEasyConn"

pxc = read("App/PxcConnection.swift")
assert "let type = Int(body.uint16LE(base))" in pxc and "x <= 2048, y <= 1024" in pxc, "PXC 触控补丁缺失"
assert "manualAddressOverride" in pxc, "手填 IP 补丁缺失"
assert "auxiliary(33, token: request.token, payload: Data())\n        default:" not in pxc, "case 32 仍在写 33 应答"
assert "let alignedWidth = size.width, alignedHeight = size.height" in pxc, "PXC 未按车机上报尺寸协商"
assert "MediaSize(width: width & ~0xF, height: height & ~0xF, fps: fps)" in pxc, "PXC ReqConfig 兜底分支未按 16 对齐到 1024×496"
assert "MediaSize(width: 1024, height: 496, fps: 30)" in read("App/EcpLink.swift"), "EcpLink 默认画布不是 1024×496"

vc = read("App/ReceiverViewController.swift")
assert "pandaCarPlayHeight: Int { 496 }" in vc, "画布高度未固定 496"
assert "bitrate: 6_000_000" in read("App/CfmotoOutput.swift"), "熊猫码率未设为 6 Mbit/s"
assert "encodeBitrate = profile.bitrate" in read("App/CfmotoOutput.swift"), "码率自适应仍会压低 6 Mbit/s"
assert "PandaEasyConn" not in vc, "VC 仍引用 PandaEasyConn"
assert "检测更新" not in vc and "联系作者" not in vc and "鸣谢与许可" not in vc and "版本信息" not in vc, "关于页残留未删"
assert "setNavigationBarHidden(true, animated: false)" not in vc.split("private func showFullscreen")[0], "首页仍隐藏导航栏"
assert "已放开 GEELY 热点限制" in vc, "GEELY 限制未放开"
assert "onCfmotoMediaSize" in vc and "negotiatedCarSize" in vc, "车机协商尺寸未联动 UI 标注"
assert "车辆名称与按钮" in vc and "从照片选择图标" in vc, "1.5 车辆名称与按钮入口缺失"
assert ".field(CWL(\"车机 IP（留空自动）\"), pandaAddressField)" in vc, "车机 IP 输入框未放进设置页"
assert 'nameField.text ?? "panda"' in vc and '"Panda"' in vc.split("legacyDefaults")[1].split("]")[0], "默认车辆名称未改为 panda"
assert "screen: screen, viewer: viewer" not in vc and "runAutoRestart(step: step + 1, level: level, count: count)" in vc, "runAutoRestart 递归参数残留"
assert "CarPlay 壁纸" in vc and "设置深色壁纸" in vc and "同时设置深色和浅色" in vc, "CarPlay 换壁纸入口缺失"
assert "guard !importingWallpaper else { return }" in vc and "CarPlay 运行中，停止后才能更换壁纸" not in vc, "壁纸页不得限制 CarPlay 运行中更换"
wallpaper = read("App/CarPlayWallpaperService.swift")
assert "writeToCPBitmapFile:flags:" in wallpaper and "CarPlayWallpaper" in wallpaper, "CarPlay 壁纸写入服务不完整"
assert "CarPlayWallpaperService.swift" in pbx, "壁纸服务未加入工程编译列表"
assert "CPBitmapCreateImagesFromData" in wallpaper and "AppSupport.framework" in wallpaper, "缺少 CPBitmap 预览解码"
assert "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images" in wallpaper, "壁纸缓存路径缺少 MappedImageCache"
assert "pairings.keys.sorted()" not in wallpaper and "pairings.allKeys" in wallpaper, "设备列表顺序未对齐 AirWall allKeys"
yaml_text = read("codemagic.yaml")
assert 'test "$DISPLAY_NAME" = "Panda"' in yaml_text and 'IPA="Panda-${SHORT_VERSION}.ipa"' in yaml_text, "打包名称未改为 Panda-版本号"
assert info["CFBundleDisplayName"] == "Panda" and info["CFBundleName"] == "Panda", "App 名称未设为 Panda"
assert '.page(CWL("日志"), icon: ("doc.text.fill", .systemGray))' in vc, "设置页缺少日志入口"
assert "func stopGracefully" in nr and "TEARDOWN" in nr and "tearDownConnectionsOnQueue" in nr, "缺少手动停止时的优雅 TEARDOWN"
assert "sameDevice.stopAndLog()" in vc and "manualStopToken == stopToken" in vc and "receiver.stopGracefully" in vc, "手动停止未先关 AirPlay 再拆 iAP2"
assert "endpointRemoved" in read("App/DirectAccessoryTransport.m"), "iAP2 端点销毁未核对返回值"
assert vc.count("func wallpaperPage()") == 1, "wallpaperPage 重复声明"
ws = read("App/CarPlayWallpaperService.swift")
assert "enum EditError: Error, LocalizedError" in ws, "壁纸 EditError 类型缺失"
assert "fromOpaque(UnsafeRawPointer(rawArray))" in ws and "fromOpaque(valuePointer)" in ws, "壁纸 CFArray/CGImage 指针转换错误"
assert "describeWallpaperError(" not in vc, "VC 引用了不存在的 describeWallpaperError"
assert "squareOpaqueIconPNG" in vc and "UIGraphicsBeginImageContextWithOptions(size, true, 1.0)" in vc, "车辆图标未固定为 8-bit RGB 不透明 PNG"
assert "UIGraphicsImageRenderer(size: size, format: format).pngData" not in vc, "vehicleIconPNG 仍用扩展范围 Renderer"
sdp = read("App/SameDeviceProbe.swift")
assert "try requestSession(configuration, includeWiFi: false)" in sdp and "includeWiFi: !configuration.ssid.isEmpty" not in sdp, "本机 CarPlay 不得携带 Wi-Fi 组覆盖系统密码"
assert "HotspotAutoStart.shared.halt()" in vc and "BackgroundRefresh.shared.cancelAll()" in vc, "手动停止未彻底关闭热点探测与后台唤醒"
assert "guard !userStopped else { return }" in vc and "guard !self.userStopped else { return }" in vc, "自动恢复/重建队列缺少 userStopped 守卫"
assert vc.count("guard let self, self.running, !self.userStopped else { return }") >= 3, "onFailure/onFinished/后台唤醒缺少运行状态守卫"
assert "func halt()" in read("App/HotspotAutoStart.swift") and "guard enabled, !halted else { return }" in read("App/HotspotAutoStart.swift"), "HotspotAutoStart 缺少 halt 实现"
assert "func cancelAll()" in read("App/BackgroundRefresh.swift") and "cancel(taskRequestWithIdentifier:" in read("App/BackgroundRefresh.swift"), "BackgroundRefresh 缺少 cancelAll 实现"
ent = read("ci/entitlements.plist")
for key in ("platform-application", "com.apple.private.security.no-container",
            "com.apple.security.exception.files.absolute-path.read-write"):
    assert key in ent, f"CI entitlements 缺少 CarPlay 换壁纸所需权限: {key}"

# 5) pbxproj 编译/资源阶段不得引用已删除的 PBXBuildFile（防止清理源码后 Xcode 编译报 missing reference）
import re
bf_defs = set(re.findall(r"([A-F0-9]{24}) = \{ isa = PBXBuildFile;", pbx))
for line in pbx.splitlines():
    if "isa = PBX" in line and "BuildPhase" in line and "files = (" in line:
        fl = line.split("files = (")[1].split(");")[0]
        ids = re.findall(r"\b[A-F0-9]{24}\b", fl)
        missing = [i for i in ids if i not in bf_defs]
        assert not missing, f"BuildPhase 存在悬空 PBXBuildFile 引用: {missing}"

print("All static assertions passed: CarPlay 1024x496, car-negotiated size adaptive, touch aligned to 1.5, GEELY open, keychain & CarPlay wallpaper entitlements in CI.")
