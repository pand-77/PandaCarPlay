#!/usr/bin/env python3
"""Deterministic source patches applied right before xcodebuild in CI.
Every replacement is asserted so an unpatched build can never be produced silently.
"""
import plistlib

BUNDLE_APP = "com.hanlinzhou.PandaTest"
BUNDLE_EXT = "com.hanlinzhou.PandaTest.PandaActivity"


def replace_exact(path: str, old: str, new: str, count: int) -> None:
    with open(path, encoding="utf-8") as f:
        text = f.read()
    actual = text.count(old)
    if actual != count:
        raise SystemExit(f"Patch assertion failed for {path}: expected {count} matches, got {actual} for {old!r}")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text.replace(old, new))


# 1) iOS 16 auth-setup fix: Pair-Verify encrypted channel + mediaSecret is enough on iOS 16,
#    where resumed sessions often skip POST /auth-setup.
nr_old = (
    "            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {\n"
    '                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))\n'
    "            }"
)
nr_new = (
    "            guard state.cipher != nil, let secret = state.verify?.mediaSecret else {\n"
    '                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))\n'
    "            }\n"
    "            if !state.authenticated {\n"
    '                log(CWL("SETUP 到达时尚未收到 auth-setup（iOS 16 行为），按已配对会话继续"))\n'
    "            }"
)
replace_exact("App/NativeReceiver.swift", nr_old, nr_new, 1)

# 2) Panda MINI panel geometry: 1024x496 (both multiples of 16; matches iOS 16 CarPlay plan height 496).
replace_exact(
    "App/CfmotoOutput.swift",
    'static let sixInch = CfmotoProfile(width: 1024, height: 515, fps: 30, bitrate: 4_500_000, label: "熊猫 8 寸")',
    'static let sixInch = CfmotoProfile(width: 1024, height: 496, fps: 30, bitrate: 4_500_000, label: "熊猫 8 寸")',
    1,
)
cfo_old = (
    "                    let size = link.mediaSize\n"
    "                    encodeWidth = Self.even(size.width)\n"
    "                    encodeHeight = Self.padded16(size.height)\n"
    "                    displayHeight = encodeHeight\n"
)
cfo_new = (
    "                    let size = link.mediaSize\n"
    "                    encodeWidth = profile.pxcWidth\n"
    "                    encodeHeight = profile.pxcHeight\n"
    "                    displayHeight = profile.pxcHeight\n"
)
replace_exact("App/CfmotoOutput.swift", cfo_old, cfo_new, 1)

# 3) Independent bundle IDs so this build coexists with other Panda apps on the phone.
pbx_path = "TDSCarKit.xcodeproj/project.pbxproj"
with open(pbx_path, encoding="utf-8") as f:
    pbx = f.read()
if "com.guodutongxun.panda.PandaActivity" not in pbx or '"com.guodutongxun.panda"' not in pbx:
    raise SystemExit("Bundle ID patterns missing in project.pbxproj")
pbx = pbx.replace("com.guodutongxun.panda", BUNDLE_APP)
if pbx.count(f'PRODUCT_BUNDLE_IDENTIFIER = "{BUNDLE_APP}"') != 2:
    raise SystemExit("Expected 2 app PRODUCT_BUNDLE_IDENTIFIER entries after patch")
if pbx.count(f'PRODUCT_BUNDLE_IDENTIFIER = "{BUNDLE_EXT}"') != 2:
    raise SystemExit("Expected 2 extension PRODUCT_BUNDLE_IDENTIFIER entries after patch")
with open(pbx_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(pbx)

# 4) Home-screen display name so it is easy to tell apart from original apps.
with open("App/Info.plist", "rb") as f:
    info = plistlib.load(f)
info["CFBundleDisplayName"] = "熊猫互联iOS16"
with open("App/Info.plist", "wb") as f:
    plistlib.dump(info, f)

print("All source patches applied and verified (1024x496).")
# retry batch 1 attempt 3 (after run #5 cancelled by GitHub)
