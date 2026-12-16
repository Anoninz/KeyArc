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


def sha(data):
    return hashlib.sha256(data).hexdigest()


def validate_pe(data):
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
    sections = [struct.unpack_from("<IIII", data, section_table + 40 * n + 8)
                for n in range(word(coff + 2))]

    def offset(rva):
        for virtual_size, base, raw_size, raw in sections:
            if base <= rva < base + min(virtual_size, raw_size):
                return raw + rva - base
        raise ValueError("Invalid PE RVA")

    directory = optional + 112
    imports = dword(directory + 8)
    if imports:
        start = offset(imports)
        for descriptor in range(start, start + dword(directory + 12), 20):
            name = dword(descriptor + 12)
            if not name:
                break
            name_offset = offset(name)
            value = data[name_offset:data.index(b"\0", name_offset)].decode("ascii").lower()
            if value == "webview2loader.dll" or value.startswith(("vcruntime", "msvcp")):
                raise ValueError(f"Unexpected distributable runtime import: {value}")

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


def package(exe, version, output):
    if not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", version):
        raise ValueError("Invalid release version")
    executable = exe.read_bytes()
    if not 0 < len(executable) < MAX_EXE:
        raise ValueError("KeyArc.exe is outside the size budget")
    info = validate_pe(executable)
    output.mkdir(parents=True, exist_ok=True)
    from build_info import package_suffix
    name = f"KeyArc-{version}{package_suffix(info)}-windows-x64.zip"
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
    if validate_pe(exe)["channel"] != "release":
        raise ValueError("Only release builds can be signed for updates")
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
    sign_cmd = actions.add_parser("sign")
    sign_cmd.add_argument("output", type=Path)
    sign_cmd.add_argument("version")
    args = parser.parse_args()
    if args.operation == "package":
        package(args.exe, args.version, args.output)
    else:
        sign(args.output, args.version)
