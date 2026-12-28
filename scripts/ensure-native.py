#!/usr/bin/env python3
"""Build the Go artifacts for Xcode, Gradle and CMake."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "android/app"
ABIS = ("armeabi-v7a", "arm64-v8a", "x86_64")


def digest(paths, settings=()):
    result = hashlib.sha256()
    for setting in settings:
        result.update(setting.encode() + b"\0")
    for path in sorted(paths):
        result.update(str(path.relative_to(ROOT)).encode() + b"\0")
        content = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                content.update(block)
        result.update(content.digest())
    return result.hexdigest()


def sources(module, script):
    yield script
    yield Path(__file__).resolve()
    for directory, dirs, files in os.walk(module):
        dirs[:] = [d for d in dirs if d not in (".git", "build") and not d.endswith(".xcframework")]
        for name in files:
            if name.endswith((".go", ".c", ".h", ".s", ".S", ".cc", ".cpp", ".m", ".syso")) or name in ("go.mod", "go.sum"):
                yield Path(directory) / name


def lock_build(handle):
    if os.name != "nt":
        import fcntl
        fcntl.flock(handle, fcntl.LOCK_EX)
        return

    import msvcrt
    handle.seek(0)
    while True:
        try:
            msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
            return
        except PermissionError:
            time.sleep(0.2)


def bash():
    if os.name == "nt":
        git = shutil.which("git")
        if git:
            for parent in list(Path(git).parents)[:3]:
                shell = parent / "bin/bash.exe"
                if shell.is_file():
                    return str(shell)
        raise SystemExit("error: install Git for Windows and add git to PATH")
    return "bash"


def ensure(module, script, outputs, settings, check, *arguments):
    cache = module / "build"
    cache.mkdir(exist_ok=True)
    stamp = cache / ("-".join((script.stem, *arguments[:1])) + ".sha256")
    with stamp.with_suffix(".lock").open("a") as lock:
        lock_build(lock)
        inputs = digest(sources(module, script), settings)

        def fingerprint():
            files = []
            for output in outputs:
                if output.is_dir():
                    files.extend(p for p in output.rglob("*") if p.is_file())
                elif output.is_file() and output.stat().st_size:
                    files.append(output)
                else:
                    return None
            return inputs + ":" + digest(files)

        if stamp.exists() and stamp.read_text() == fingerprint():
            print(f">> {module.name} {script.stem} up to date", flush=True)
            return
        if check:
            raise SystemExit(f"error: stale {module.name}, rebuild {script.stem} without --check")
        print(f">> rebuilding {module.name} ({script.name})", flush=True)
        subprocess.run([bash(), script.as_posix(), *arguments], cwd=module, check=True)
        value = fingerprint()
        if not value or inputs != digest(sources(module, script), settings):
            raise SystemExit(f"error: missing output or inputs changed while building {module.name}")
        stamp.write_text(value)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=("apple", "android", "windows", "linux"))
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    os.chdir(ROOT)
    engine = ROOT / "native/mihomocore"
    gateway = ROOT / "native/libagw"
    if not (gateway / "upstream/go.mod").is_file():
        raise SystemExit("error: run git submodule update --init --recursive")
    env = os.environ
    if args.platform == "apple":
        env["PATH"] += ":/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin"
    env["GOWORK"] = "off"
    env["GOTOOLCHAIN"] = "go" + (ROOT / ".go-version").read_text().strip()
    settings = [subprocess.check_output(["go", "env", "GOVERSION"], text=True)]
    if args.platform == "apple":
        # Xcode passes the target SDK even when building a different slice.
        for key in ("SDKROOT", "TOOLCHAINS", "MACOSX_DEPLOYMENT_TARGET", "IPHONEOS_DEPLOYMENT_TARGET"):
            env.pop(key, None)
        settings.append(subprocess.check_output(["xcodebuild", "-version"], text=True))
        for key, default in (("UNIVERSAL", "1"), ("IOS", "1"), ("MACOS_MIN", "12.0"), ("IOS_MIN", "15.0")):
            settings.append(key + "=" + env.setdefault(key, default))
        for module, name in ((engine, "MihomoCore"), (gateway, "Libagw")):
            ensure(module, module / "build-xcframework.sh", [module / (name + ".xcframework")], settings, args.check)
    elif args.platform in ("windows", "linux"):
        target = args.platform
        win = target == "windows"
        arch = "amd64" if win else subprocess.check_output(["go", "env", "GOARCH"], text=True).strip()
        if arch not in ("amd64", "arm64"):
            raise SystemExit(f"error: unsupported {target} architecture {arch}")
        settings.extend([target, arch])
        directory = ROOT / "build" / target / "service"
        service = [directory / "tunnel-service.exe", directory / "wintun.dll"] if win else [directory / "tunnel-service"]
        ensure(engine, ROOT / "scripts/build-tunnel-service.sh", service, settings, args.check, target, arch)
        library = gateway / "build" / target / ("libagw.dll" if win else "libagw.so")
        builder = gateway / ("build-dll.sh" if win else "build-linux.sh")
        ensure(gateway, builder, [library], settings + [env.get("CC", "")], args.check)
    else:
        ndk = (ROOT / "android/ndk-version").read_text().strip()
        sdk = env.setdefault("ANDROID_HOME", env.get("ANDROID_SDK_ROOT") or str(Path.home() / "Library/Android/sdk"))
        env["ANDROID_NDK_HOME"] = str(Path(sdk) / "ndk" / ndk)
        if not Path(env["ANDROID_NDK_HOME"], "source.properties").is_file():
            raise SystemExit(f'error: install NDK with sdkmanager "ndk;{ndk}"')
        settings.extend([ndk, env.get("ANDROID_API", "24")])
        ensure(engine, engine / "build-aar.sh", [APP / "libs/mihomocore.aar"], settings, args.check)
        libs = [APP / "src/main/jniLibs" / abi / "libagw.so" for abi in ABIS]
        ensure(gateway, gateway / "build-so.sh", libs, settings, args.check)


if __name__ == "__main__":
    main()
