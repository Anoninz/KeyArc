"""Package and attest the single MSVC Windows binary for KeyArc releases."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

MAX_EXE = 20_000_000
# Exact system DLL and API-set names used by the Windows client and MSVC build.
SYSTEM_DLLS = {
    "advapi32.dll", "api-ms-win-core-synch-l1-2-0.dll",
    "api-ms-win-shcore-scaling-l1-1-1.dll", "bcrypt.dll", "bcryptprimitives.dll",
    "combase.dll", "crypt32.dll", "gdi32.dll", "iphlpapi.dll", "kernel32.dll",
    "ntdll.dll", "ole32.dll", "oleaut32.dll", "shell32.dll", "shlwapi.dll",
    "user32.dll", "winhttp.dll", "ws2_32.dll", "wtsapi32.dll",
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def validate_build_info(info, channel, device_sharing):
    from build_info import git

    if (channel not in ("ci", "dev", "release")
            or not isinstance(info, dict) or info.get("channel") != channel):
        raise ValueError(f"Expected build channel {channel!r}")
    commit = info.get("commit")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise ValueError("Expected a complete build commit SHA")
    if os.environ.get("GITHUB_ACTIONS") == "true":
        checkout = git("rev-parse", "HEAD")
        if commit != checkout or checkout != os.environ.get("GITHUB_SHA"):
            raise ValueError("Build commit, checkout HEAD and GITHUB_SHA must match")
    if info.get("deviceSharing") is not device_sharing:
        raise ValueError(f"Expected deviceSharing to be the JSON boolean {str(device_sharing).lower()}")


def validate_pe(data, import_report=None):
    def word(offset):
        return struct.unpack_from("<H", data, offset)[0]

    def dword(offset):
        return struct.unpack_from("<I", data, offset)[0]

    pe = dword(0x3c)
    coff = pe + 4
    optional = coff + 20
    if (data[:2] != b"MZ" or data[pe:coff] != b"PE\0\0"
            or word(coff) != 0x8664 or word(optional) != 0x20b
            or word(optional + 68) != 2):
        raise ValueError("Expected an x64 PE32+ GUI executable")

    section_table = optional + word(coff + 16)
    directory = optional + 112
    directory_count = dword(optional + 108)
    if (directory_count < 3 or directory + 8 * directory_count > section_table
            or section_table + 40 * word(coff + 2) > len(data)):
        raise ValueError("Invalid PE section table or data directories")
    sections = [struct.unpack_from("<IIII", data, section_table + 40 * n + 8)
                for n in range(word(coff + 2))]

    def file_range(rva):
        for virtual_size, base, raw_size, raw in sections:
            size = min(virtual_size, raw_size)
            if base <= rva < base + size and raw + raw_size <= len(data):
                return raw + rva - base, raw + size
        raise ValueError(f"Invalid PE RVA 0x{rva:x}")

    def offset(rva):
        return file_range(rva)[0]

    def dll_imports(index, layout, name_index, label):
        if index >= directory_count:
            return []
        rva, size = struct.unpack_from("<II", data, directory + 8 * index)
        if (rva, size) == (0, 0):
            return []
        width = struct.calcsize(layout)
        if not rva or not size or size % width:
            raise ValueError(f"Invalid {label} import directory")
        start, limit = file_range(rva)
        end = start + size
        if end > limit:
            raise ValueError(f"Truncated {label} import directory")
        names = set()
        for pos in range(start, end, width):
            fields = struct.unpack_from(layout, data, pos)
            if not any(fields):
                if any(data[pos:end]):
                    raise ValueError(f"Data after {label} import terminator")
                return sorted(names)
            if not fields[name_index] or (index == 13 and fields[0] != 1):
                raise ValueError(f"Invalid {label} import descriptor")
            name_start, name_limit = file_range(fields[name_index])
            name_end = data.find(b"\0", name_start, name_limit)
            if name_end <= name_start:
                raise ValueError(f"Invalid {label} import name")
            name = data[name_start:name_end].decode("ascii").lower()
            if name not in SYSTEM_DLLS:
                raise ValueError(f"Unexpected {label} DLL import: {name}")
            names.add(name)
            # Both tables have an IAT. Delay imports also require a name table.
            for table in ((fields[3], fields[4]) if index == 13 else (fields[4], fields[0] or fields[4])):
                if not table:
                    raise ValueError(f"Missing {label} import thunk table")
                thunk_start, thunk_limit = file_range(table)
                if thunk_limit - thunk_start < 8:
                    raise ValueError(f"Truncated {label} import thunk table")
        raise ValueError(f"Missing {label} import terminator")

    imports = dll_imports(1, "<5I", 3, "normal")
    delay_imports = dll_imports(13, "<8I", 1, "delay")
    if import_report is not None:
        import_report.update(imports=imports, delayImports=delay_imports)

    resource = offset(dword(directory + 16))

    def children(relative):
        start = resource + relative
        count = word(start + 12) + word(start + 14)
        return [struct.unpack_from("<II", data, start + 16 + n * 8) for n in range(count)]

    def entry(relative, wanted):
        matches = [target for name, target in children(relative) if name == wanted]
        if len(matches) != 1 or matches[0] & 0x80000000 == 0:
            raise ValueError("Expected a unique embedded resource")
        return matches[0] & 0x7fffffff

    def payload(kind, ident):
        languages = children(entry(entry(0, kind), ident))
        if not languages:
            raise ValueError("Missing resource language")
        rva, size = struct.unpack_from("<II", data, resource + languages[0][1])
        return data[offset(rva):offset(rva) + size]

    group = payload(14, 1)
    if struct.unpack_from("<HHH", group) != (0, 1, 7):
        raise ValueError("Expected seven KeyArc icons")
    for i, size in enumerate((16, 24, 32, 48, 64, 128, 256)):
        width, height, length, ident = struct.unpack_from("<BB6xIH", group, 6 + i * 14)
        png = payload(3, ident)
        if ((width or 256, height or 256) != (size, size) or len(png) != length
                or not png.startswith(b"\x89PNG\r\n\x1a\n")
                or struct.unpack_from(">II", png, 16) != (size, size)):
            raise ValueError("Invalid KeyArc icon frame")

    candidates = children(entry(entry(0, 24), 1))
    if not candidates:
        raise ValueError("Missing embedded manifest language")
    for _, target in candidates:
        rva, length = struct.unpack_from("<II", data, resource + target)
        raw = offset(rva)
        root = ET.fromstring(data[raw:raw + length])
        level = root.find(".//{*}requestedExecutionLevel")
        dpi = root.find(".//{*}dpiAwareness")
        if (level is None or level.get("level") != "asInvoker"
                or level.get("uiAccess") != "false" or dpi is None
                or "PerMonitorV2" not in (dpi.text or "")):
            raise ValueError("Missing asInvoker or PerMonitorV2 manifest declaration")
    return json.loads(payload(10, 1))


def package(exe, version, output, expected_sharing=None):
    if not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", version):
        raise ValueError("Invalid release version")
    executable = exe.read_bytes()
    if not 0 < len(executable) < MAX_EXE:
        raise ValueError("KeyArc.exe is outside the size budget")
    imports = {}
    info = validate_pe(executable, imports)
    if not isinstance(info, dict):
        raise ValueError("Expected a JSON build metadata object")
    actions = os.environ.get("GITHUB_ACTIONS") == "true"
    channel = os.environ.get("KEYARC_CHANNEL", "ci" if actions else info.get("channel"))
    if expected_sharing is None:
        expected_sharing = (not actions and channel == "dev"
                            and os.environ.get("KEYARC_DEVICE_SHARING") == "1")
    local_dev = not actions and channel == "dev"
    manual_ci = channel == "ci" and os.environ.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
    if expected_sharing and not (local_dev or manual_ci):
        raise ValueError("Device Sharing in CI requires a manual ci build")
    sharing = expected_sharing
    validate_build_info(info, channel, sharing)
    output.mkdir(parents=True, exist_ok=True)
    from build_info import package_suffix
    variant = "-S" if sharing else ""
    name = f"KeyArc-{version}{package_suffix(info)}{variant}-windows-x64.zip"
    archive = output / name
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_STORED) as package_file:
        package_file.write(exe, "KeyArc.exe")
    binary = archive.read_bytes()
    manifest = dict(version=version, architecture="x86_64-pc-windows-msvc", archive=name,
                    zipBytes=len(binary), zipSha256=sha(binary),
                    exeBytes=len(executable), exeSha256=sha(executable))
    (output / f"{name}.json").write_text(json.dumps(manifest, separators=(",", ":")) + "\n", encoding="utf-8")
    (output / "update-public-key.txt").write_text(os.environ.get("KEYARC_WINDOWS_UPDATE_PUBKEY", ""), encoding="ascii")
    print(f"Verified KeyArc.exe ({len(executable)} B) and {name} ({len(binary)} B)")
    print("PE checks passed: x64 GUI, seven icon frames, asInvoker, PerMonitorV2, size < 20 MB")
    print(json.dumps(dict(build=info, **imports, **manifest), indent=2))


def sign(output, version):
    archive = output / f"KeyArc-{version}-windows-x64.zip"
    manifest_path = archive.with_suffix(".zip.json")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if (manifest["version"] != version or manifest["architecture"] != "x86_64-pc-windows-msvc"
            or manifest["archive"] != archive.name):
        raise ValueError("Incorrect release manifest")
    raw = archive.read_bytes()
    if len(raw) != manifest["zipBytes"] or sha(raw) != manifest["zipSha256"]:
        raise ValueError("Archive does not match its release manifest")
    with zipfile.ZipFile(archive) as package_file:
        if package_file.namelist() != ["KeyArc.exe"]:
            raise ValueError("Unexpected archive contents")
        exe = package_file.read("KeyArc.exe")
    if len(exe) != manifest["exeBytes"] or sha(exe) != manifest["exeSha256"]:
        raise ValueError("Executable does not match its release manifest")
    if not 0 < len(exe) < MAX_EXE:
        raise ValueError("KeyArc.exe is outside the size budget")
    validate_build_info(validate_pe(exe), "release", False)
    pinned = (output / "update-public-key.txt").read_text(encoding="ascii")
    if not re.fullmatch("[0-9a-fA-F]{64}", pinned):
        raise ValueError("No update public key was embedded in the build")

    with tempfile.TemporaryDirectory(prefix="keyarc-sign-") as directory:
        private = Path(directory) / "ed25519.pem"
        private.touch(mode=0o600, exist_ok=False)
        private.write_bytes(base64.b64decode(os.environ["KEYARC_WINDOWS_UPDATE_SIGNING_KEY"], validate=True))
        signature = archive.with_suffix(".zip.sig")
        # Node's built-in Ed25519 works on the existing CI runners and locally
        # on macOS, whose system openssl may lack Ed25519 signing support.
        script = """
        const crypto = require("node:crypto");
        const fs = require("node:fs");
        const [pem, manifest, pin, output] = process.argv.slice(1);
        const privateKey = crypto.createPrivateKey(fs.readFileSync(pem));
        const publicKey = crypto.createPublicKey(privateKey).export({format: "der", type: "spki"});
        const expected = Buffer.from("302a300506032b6570032100" + pin, "hex");
        if (privateKey.asymmetricKeyType !== "ed25519" || !publicKey.equals(expected)) {
            throw new Error("Release signing key does not match the client's embedded Ed25519 public key");
        }
        fs.writeFileSync(output, crypto.sign(null, fs.readFileSync(manifest), privateKey));
        """
        subprocess.run(["node", "-e", script, private, manifest_path, pinned, signature], check=True)
        if signature.stat().st_size != 64:
            raise ValueError("Invalid Ed25519 signature size")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="operation", required=True)
    package_cmd = actions.add_parser("package")
    package_cmd.add_argument("exe", type=Path)
    package_cmd.add_argument("version")
    package_cmd.add_argument("output", type=Path)
    package_cmd.add_argument("--expect-device-sharing", choices=("true", "false"))
    sign_cmd = actions.add_parser("sign")
    sign_cmd.add_argument("output", type=Path)
    sign_cmd.add_argument("version")
    args = parser.parse_args()
    if args.operation == "package":
        sharing = None if args.expect_device_sharing is None else args.expect_device_sharing == "true"
        package(args.exe, args.version, args.output, sharing)
    else:
        sign(args.output, args.version)
