import base64
import hashlib
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZipFile


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def verify_signer(report, fingerprint):
    expected = fingerprint.replace(":", "").lower()
    require(re.fullmatch(r"[a-f0-9]{64}", expected), "Invalid expected certificate fingerprint")
    blocks = re.findall(
        r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", report, re.S
    )
    require(blocks and len(blocks) == report.count("-----BEGIN CERTIFICATE-----"),
            "Missing or incomplete APK signer certificate")
    for block in blocks:
        der = base64.b64decode("".join(block.split()), validate=True)
        actual = hashlib.sha256(der).hexdigest()
        print(f"APK signer certificate SHA-256: {actual}")
        require(actual == expected, "Unexpected APK signer")


def verify_apk(archive, version, build):
    tools = Path(os.environ["ANDROID_HOME"]) / "build-tools"
    candidates = list(tools.glob("*/aapt"))
    require(candidates, "Missing Android build-tools/aapt")
    aapt = max(candidates, key=lambda path: tuple(map(int, re.findall(r"\d+", path.parent.name))))
    report = subprocess.check_output(
        [aapt.with_name("apksigner"), "verify", "--print-certs-pem", archive.filename],
        text=True,
    )
    verify_signer(report, os.environ["FINGERPRINT"])
    badging = subprocess.check_output([aapt, "dump", "badging", archive.filename], text=True)
    package = next((line for line in badging.splitlines() if line.startswith("package:")), "")
    fields = dict(re.findall(r"(\w+)='([^']*)'", package))
    require(fields.get("name") == "dev.aer.rdp", "Unexpected APK application ID")
    require(fields.get("versionName") == version, "Unexpected APK versionName")
    require(fields.get("versionCode") == build, "Unexpected APK versionCode")
    require("application-debuggable" not in badging.splitlines(), "Debuggable APK")
    libraries = {
        entry.filename for entry in archive.infolist()
        if entry.filename.startswith("lib/") and entry.filename.endswith(".so")
    }
    abis = {"arm64-v8a", "x86_64"}
    require({name.split("/")[1] for name in libraries} == abis, "Unexpected APK architectures")
    for abi in abis:
        for library in ("librdp_ffi.so", "libc++_shared.so", "libflutter.so", "libapp.so"):
            name = f"lib/{abi}/{library}"
            require(name in libraries and archive.getinfo(name).file_size > 0, f"Missing {name}")


def verify_ipa(archive, version, build):
    app = "Payload/Runner.app/"
    info = plistlib.loads(archive.read(app + "Info.plist"))
    expected = {
        "CFBundleIdentifier": "dev.aer.aerRdp",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "CFBundleExecutable": "Runner",
        "DTPlatformName": "iphoneos",
    }
    for field, value in expected.items():
        require(info.get(field) == value, f"Unexpected IPA {field}")
    privacy = plistlib.loads(archive.read(app + "PrivacyInfo.xcprivacy"))
    require(privacy.get("NSPrivacyTracking") is False, "Unexpected privacy tracking declaration")
    for name in archive.namelist():
        require(not name.startswith(app + "_CodeSignature/"), "Unexpected app signature")
        require(not name.endswith("/embedded.mobileprovision"), "Unexpected provisioning profile")
    with tempfile.TemporaryDirectory() as directory:
        binary = Path(directory) / "Runner"
        binary.write_bytes(archive.read(app + "Runner"))
        subprocess.run(["xcrun", "lipo", binary, "-verify_arch", "arm64"], check=True)
        symbols = subprocess.check_output(
            ["xcrun", "nm", "-arch", "arm64", "-gUj", binary], text=True
        ).splitlines()
        for symbol in ("frb_pde_ffi_dispatcher_primary", "frb_pde_ffi_dispatcher_sync"):
            require("_" + symbol in symbols, f"Missing exported Rust symbol {symbol}")


def verify(path):
    manifest = Path("pubspec.yaml").read_text(encoding="utf-8")
    match = re.search(r"^version:\s*(\d+\.\d+\.\d+)\+([1-9]\d*)\s*$", manifest, re.M)
    require(match, "Expected version: X.Y.Z+BUILD in pubspec.yaml")
    validators = {".apk": verify_apk, ".ipa": verify_ipa}
    require(path.suffix in validators, "Expected an APK or IPA")
    with ZipFile(path) as archive:
        require(archive.testzip() is None, "Corrupt release archive")
        validators[path.suffix](archive, *match.groups())
    print(f"Verified {path.name} {match[1]}+{match[2]}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
