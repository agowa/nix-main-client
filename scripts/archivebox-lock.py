#!/usr/bin/env python3
"""Regenerate the wheel manifest that pkgs/archivebox installs from.

    scripts/archivebox-lock.py                                   # refresh the base lock
    scripts/archivebox-lock.py add abx-telegram -o plugins/archivebox-telegram.nix \
                                            -l plugins/archivebox-telegram.txt

What it does, in order:

  1. asks this repository's pinned nixpkgs which CPython it ships (the manifest is ABI-bound to
     that minor version, so the interpreter is never guessed), and builds `uv` out of the same
     nixpkgs so resolution happens with the toolchain this machine will actually use;
  2. lets uv resolve ArchiveBox (plus anything else given on the command line) into a fully pinned
     lock file with hashes - the same resolver pip users get;
  3. turns that lock into one entry per distribution file, choosing for each package the file the
     lock allows that fits this interpreter and x86_64-linux (cpXY wheel > abi3 wheel > pure python
     wheel > sdist), and writes the Nix manifest pkgs/archivebox/default.nix consumes.

Network access is needed (PyPI); nothing it fetches is executed here, and every URL it writes down
is accompanied by the hash the resolver chose, which nix verifies at build time.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import tarfile
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
ARCH = "x86_64"


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, text=True, capture_output=True, **kw)


def pinned_nixpkgs() -> str:
    """Path of the nixpkgs this flake pins (it is a path input, so this stays offline)."""
    try:
        meta = json.loads(run(["nix", "flake", "metadata", "--json", "."], cwd=REPO).stdout)
        locked = meta["locks"]["nodes"]["nixpkgs"]["locked"]
        path = locked.get("path") or locked.get("dir")
        if path:
            return str(Path(path).resolve())
    except Exception as exc:  # noqa: BLE001 - fall through to a clearer error below
        print(f"note: could not read the flake lock ({exc})", file=sys.stderr)
    sys.exit("could not find this repository's pinned nixpkgs; pass --nixpkgs")


def interpreter(nixpkgs: str) -> tuple[int, int]:
    out = run(
        ["nix-instantiate", "--eval", "--strict", "--expr",
         f'(import {nixpkgs} {{}}).python3.pythonVersion']
    ).stdout.strip().strip('"')
    major, minor = out.split(".")[:2]
    return int(major), int(minor)


def uv_binary(nixpkgs: str) -> str:
    print(f"· building uv from {nixpkgs}", file=sys.stderr)
    out = run(["nix-build", "-E", f'with import {nixpkgs} {{}}; uv', "--no-out-link"],
              cwd=REPO).stdout.strip()
    return os.path.join(out, "bin", "uv")


def compile_lock(uv: str, specs: list[str], py: tuple[int, int], out: Path) -> None:
    req = out.with_suffix(".in.txt")
    req.write_text("\n".join(specs) + "\n")
    print(f"· resolving {', '.join(specs)} for cpython {py[0]}.{py[1]} / linux_{ARCH}", file=sys.stderr)
    run([uv, "pip", "compile", "--generate-hashes",
         "--python-version", f"{py[0]}.{py[1]}",
         "--python-platform", f"{ARCH}-unknown-linux-gnu",
         str(req), "-o", str(out)], cwd=REPO)
    req.unlink()


def parse_lock(path: Path):
    entries, cur = [], None
    for line in path.read_text().splitlines():
        m = re.match(r"^([A-Za-z0-9._-]+)==(\S+)", line)
        if m:
            cur = [m.group(1), m.group(2), set()]
            entries.append(cur)
        for h in re.findall(r"--hash=sha256:([0-9a-f]{64})", line):
            if cur:
                cur[2].add(h)
    return [(n, v, h) for n, v, h in entries]


def pypi(name: str, version: str):
    url = f"https://pypi.org/pypi/{name}/{version}/json"
    last = None
    for _ in range(4):
        try:
            with urllib.request.urlopen(url, timeout=90) as r:
                return json.load(r)
        except Exception as exc:  # noqa: BLE001 - PyPI is flaky; retry a few times then give up
            last = exc
    raise SystemExit(f"could not read {url}: {last}")


def wheel_rank(fn: str, py: tuple[int, int]):
    """Rank a wheel for our interpreter/platform; None means it cannot be loaded here."""
    if not fn.endswith(".whl"):
        return None
    parts = fn[:-4].split("-")
    if len(parts) < 5:
        return None
    pytag, abitag, plattag = parts[-3], parts[-2], "-".join(parts[-1:])
    plats = plattag.split(".")
    if not any(p == "any" or (p.startswith("manylinux") and ARCH in p) or p == ARCH for p in plats):
        return None

    m = re.match(r"^cp(\d)(\d+)$", pytag)
    if m:
        v = (int(m.group(1)), int(m.group(2)))
        # the ABI tag has to match exactly too: cp314t is the free-threaded build and a normal
        # interpreter cannot load its extension modules, however close the name looks.
        if pytag == f"cp{py[0]}{py[1]}" and abitag == pytag:
            return 0
        if abitag == "abi3" and v <= py:
            return 1
        return None

    for p in pytag.split("."):
        mm = re.match(r"^py(\d)(\d+)?$", p)
        if mm:
            v = (int(mm.group(1)), int(mm.group(2) or 0))
            if v[0] * 100 + v[1] <= py[0] * 100 + py[1]:
                return 2  # pure python
    return None


def build_manifest(lock: Path, out: Path, py: tuple[int, int]) -> int:
    chosen, problems = [], []
    for name, version, hashes in parse_lock(lock):
        data = pypi(name, version)
        candidates = []
        for f in data.get("urls", []):
            if f["digests"]["sha256"] not in hashes:  # only what the resolver allowed
                continue
            if f["packagetype"] == "bdist_wheel":
                r = wheel_rank(f["filename"], py)
                if r is not None:
                    candidates.append((r, f))
            elif f["packagetype"] == "sdist":
                candidates.append((9, f))
        if not candidates:
            problems.append(f"{name}=={version}: nothing the lock allows loads on cpython {py[0]}.{py[1]} linux_{ARCH}")
            continue
        candidates.sort(key=lambda x: (x[0], x[1]["filename"]))
        rank, f = candidates[0]
        chosen.append({
            "pname": data["info"]["name"],
            "version": version,
            "filename": f["filename"],
            "url": f["url"],
            "hash": "sha256-" + base64.b64encode(bytes.fromhex(f["digests"]["sha256"])).decode(),
            "kind": "wheel" if rank < 9 else "sdist",
        })

    chosen.sort(key=lambda e: (e["pname"].lower(), e["version"]))
    with out.open("w") as fh:
        fh.write("# Generated by scripts/archivebox-lock.py - do not edit by hand.\n")
        argv = " ".join(["scripts/archivebox-lock.py"] + sys.argv[1:])
        fh.write("#\n# regenerate:\n#   " + argv + "\n#\n")
        fh.write('# interpreter: the CPython minor version these files were resolved for; the build\n')
        fh.write("# refuses another one, because cpXY wheels are ABI-bound to it.\n")
        fh.write("{\n")
        fh.write(f'  interpreter = "{py[0]}.{py[1]}";\n')
        fh.write("  files = [\n")
        for e in chosen:
            fh.write("    {\n")
            for k in ("pname", "version", "filename", "url", "hash", "kind"):
                fh.write(f'      {k} = "{e[k]}";\n')
            fh.write("    }\n")
        fh.write("  ];\n}\n")

    sdists = [e["filename"] for e in chosen if e["kind"] == "sdist"]
    print(f"· {len(chosen)} distributions -> {out} "
          f"({len(chosen) - len(sdists)} wheels, {len(sdists)} built from sdist)")
    for s in sdists:
        print(f"    SDIST  {s}")
    for p in problems:
        print(f"    PROBLEM {p}", file=sys.stderr)
    return 1 if problems else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", nargs="?", default="base", choices=["base", "add"],
                    help="base rewrites pkgs/archivebox; add writes a separate plugin manifest")
    ap.add_argument("specs", nargs="*", help="extra requirement specs (e.g. abx-telegram>=1.0)")
    ap.add_argument("-o", "--manifest", default=None)
    ap.add_argument("-l", "--lock", default=None)
    ap.add_argument("--nixpkgs", default=None, help="path to nixpkgs (default: this flake's input)")
    args = ap.parse_args()

    if args.mode == "base":
        manifest = Path(args.manifest) if args.manifest else REPO / "pkgs/archivebox/manifest.nix"
        lock = Path(args.lock) if args.lock else REPO / "pkgs/archivebox/lock.txt"
        m = (re.search(r'pname = "archivebox";\n +version = "([^"]+)";', manifest.read_text())
             if manifest.exists() else None)
        if m:  # pin what is already installed, so a plain re-run only changes what PyPI changed
            spec = f"archivebox=={m.group(1)}"
        # An explicit `archivebox==X` on the command line replaces the pin that is already installed,
        # which is how a version bump is expressed; anything else is added alongside it.
        requested = [x for x in args.specs if re.match(r"^archivebox([=<>!~]|$)", x)]
        others = [x for x in args.specs if x not in requested]
        specs = (requested or [spec]) + others
    else:
        manifest = Path(args.manifest) if args.manifest else sys.exit("add mode needs -o <manifest.nix>")
        lock = Path(args.lock) if args.lock else manifest.with_suffix(".txt")
        specs = list(args.specs) or sys.exit("add mode needs at least one requirement spec")

    nixpkgs = args.nixpkgs or pinned_nixpkgs()
    py = interpreter(nixpkgs)
    uv = uv_binary(nixpkgs)

    lock.parent.mkdir(parents=True, exist_ok=True)
    manifest.parent.mkdir(parents=True, exist_ok=True)
    compile_lock(uv, specs, py, lock)
    return build_manifest(lock, manifest, py)


if __name__ == "__main__":
    sys.exit(main())
