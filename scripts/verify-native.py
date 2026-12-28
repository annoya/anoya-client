#!/usr/bin/env python3
"""Check packaged Go libraries and tunnel binaries."""
import ctypes
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parents[1]
FFI = (ROOT / "lib/core/amnezia/agw_ffi.dart").read_text()
SYMBOLS = set(re.findall(r"'(agw_\w+)'", FFI))


def check_exports(exports, prefix=""):
    absent = [name for name in sorted(SYMBOLS) if prefix + name not in exports.split()]
    if absent or not SYMBOLS:
        raise SystemExit(f"error: check libagw exports, missing {absent}")
    print(f"Verified {len(SYMBOLS)} gateway exports")


def executable(bundle):
    base = bundle / "Contents" if (bundle / "Contents").exists() else bundle
    info = plistlib.loads((base / "Info.plist").read_bytes())
    folder = base / "MacOS" if base != bundle else base
    return folder / info["CFBundleExecutable"]


def apple(archive):
    app, = (archive / "Products/Applications").glob("*.app")
    extension, = app.glob("**/PlugIns/Tunnel.appex")
    binary = executable(app)
    for arch in subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split():
        exports = subprocess.check_output(["xcrun", "dyld_info", "-arch", arch, "-exports", binary], text=True)
        check_exports(exports, "_")
        subprocess.run(["xcrun", "lipo", executable(extension), "-verify_arch", arch], check=True)
    if b"main.MihomoStart" not in executable(extension).read_bytes():
        raise SystemExit("error: missing Go entry point in Tunnel.appex")
    print("Verified embedded Mihomo tunnel")


def android(apk):
    sdk = Path(os.environ["ANDROID_HOME"])
    analyzer = sdk / "cmdline-tools/latest/bin/apkanalyzer"
    manifest = ET.fromstring(subprocess.check_output([analyzer, "manifest", "print", apk]))
    ns = "{http://schemas.android.com/apk/res/android}"
    service, = [s for s in manifest.findall("application/service")
                if s.get(ns + "name", "").endswith(".MihomoVpnService")]
    if service.get(ns + "process") != ":tunnel" or service.get(ns + "permission") != "android.permission.BIND_VPN_SERVICE":
        raise SystemExit("error: invalid VPN service registration")
    ndk = sdk / "ndk" / (ROOT / "android/ndk-version").read_text().strip()
    nm, = ndk.glob("toolchains/llvm/prebuilt/*/bin/llvm-nm")
    with zipfile.ZipFile(apk) as package, tempfile.TemporaryDirectory() as tmp:
        for abi in ("armeabi-v7a", "arm64-v8a", "x86_64"):
            def exports(library):
                path = package.extract(f"lib/{abi}/{library}.so", tmp)
                return subprocess.check_output([nm, "-D", "--defined-only", path], text=True)
            if "Java_mobile_Mobile_start" not in exports("libgojni").split():
                raise SystemExit(f"error: missing JNI start for {abi}")
            check_exports(exports("libagw"))
            print(f"Verified VPN service libraries for {abi}")


def desktop(bundle):
    win = os.name == "nt"
    target = "windows" if win else "linux"
    arch = "arm64" if bundle.parent.parent.name == "arm64" else "amd64"
    app = bundle / ("Anoya.exe" if win else "anoya")
    if not app.is_file():
        raise SystemExit(f"error: missing {app}")
    directory = ROOT / "build" / target / "service"
    service = directory / ("tunnel-service.exe" if win else "tunnel-service")
    metadata = subprocess.check_output(["go", "version", "-m", service], text=True)
    for expected in ("mihomocore/cmd/tunnel-service", "github.com/metacubex/mihomo",
                     "GOOS=" + target, "GOARCH=" + arch):
        if expected not in metadata.split():
            raise SystemExit(f"error: {service.name} missing {expected}")
    if win:
        driver = ctypes.WinDLL(str(directory / "wintun.dll"))
        getattr(driver, "WintunCreateAdapter")
    path = bundle / ("libagw.dll" if win else "lib/libagw.so")
    gateway = ctypes.CDLL(str(path.resolve()))
    check_exports(" ".join(name for name in SYMBOLS if hasattr(gateway, name)))
    print(f"Verified {target}/{arch} service and gateway ABI {gateway.agw_abi_version()}")


if __name__ == "__main__":
    artifact = Path(sys.argv[1])
    if artifact.suffix == ".apk":
        android(artifact)
    elif artifact.suffix == ".xcarchive":
        apple(artifact)
    elif artifact.is_dir():
        desktop(artifact)
    else:
        raise SystemExit("expected an .xcarchive, universal .apk or desktop bundle")
