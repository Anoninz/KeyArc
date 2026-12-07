"""Check locked crate licenses and emit their packaged attribution texts."""

import collections
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ALLOWED = {
    "Apache-2.0", "BSD-3-Clause", "ISC", "LLVM-exception", "MIT",
    "Unicode-3.0", "Unlicense",
}
# These exact packages omit the repository MIT text from their crates.io archives.
# Verified at their .cargo_vcs_info.json commits edc2caf88617 and dffa41a8a46d.
UPSTREAM_NOTICES = {
    ("webview2-com", "0.39.1"): "webview2-rs-MIT.txt",
    ("webview2-com-sys", "0.39.1"): "webview2-rs-MIT.txt",
    ("webview2-com-macros", "0.8.1"): "webview2-rs-MIT.txt",
}
NOTICE_FILE = re.compile(r"^(licen[cs]e|copying|notice|copyright|unlicense)", re.I)


def packaged_notices(crate):
    directory = Path(crate["manifest_path"]).parent
    return [
        path for path in sorted(directory.iterdir())
        if path.is_file() and NOTICE_FILE.match(path.name)
    ]


def main():
    metadata = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--locked", "--format-version", "1"], cwd=ROOT,
    ))
    crates = {
        (crate["name"], crate["version"]): crate
        for crate in metadata["packages"] if crate["source"]
    }
    # Cargo.lock metadata has a stable name/version/source header for each package.
    locked = set(re.findall(
        r'^\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"\nsource = ',
        (ROOT / "Cargo.lock").read_text(), re.M,
    ))
    if set(crates) != locked:
        sys.exit("Cargo metadata did not include all locked registry dependencies")

    inventory = []
    texts = collections.defaultdict(list)
    for name, version in sorted(locked):
        crate = crates[(name, version)]
        expression = crate["license"] or ""
        terms = set(re.findall(r"[\w.-]+", expression)) - {"AND", "OR", "WITH"}
        if not terms or not terms <= ALLOWED:
            sys.exit(f"Unapproved or missing license for {name} {version}: {expression!r}")
        label = f"{name} {version}"
        inventory.append(f"{label} — {expression}")
        files = packaged_notices(crate)
        if not files and name == "asn1-rs-impl":
            # This workspace member omits copies of its repository's license files.
            for (root_name, _), related in sorted(crates.items()):
                if root_name == "asn1-rs" and related["repository"] == crate["repository"]:
                    files = packaged_notices(related)
                    break
        if not files and (name, version) in UPSTREAM_NOTICES:
            files = [ROOT / "core" / "licenses" / UPSTREAM_NOTICES[(name, version)]]
        if not files:
            sys.exit(f"No license text in locked crate {label}")
        for path in files:
            texts[path.read_bytes()].append(f"{label} ({path.name})")

    out = sys.stdout.buffer
    out.write(("KeyArc Rust dependency notices\n\n" + "\n".join(inventory) + "\n").encode())
    for data, labels in texts.items():
        out.write(("\n" + "=" * 72 + "\n" + "\n".join(labels) + "\n\n").encode())
        out.write(data)
        out.write(b"\n")
    print(f"Verified permissive license metadata for all {len(locked)} locked registry crates.", file=sys.stderr)


if __name__ == "__main__":
    main()
