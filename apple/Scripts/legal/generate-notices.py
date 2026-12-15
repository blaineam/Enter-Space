#!/usr/bin/env python3
"""Generate THIRD_PARTY_NOTICES.txt for Enter Space (Apple apps).

Sources, all reproducible from the repository plus the pinned Go module cache:
  * Swift packages: EnterSpace.xcodeproj/.../Package.resolved, with curated
    metadata in Scripts/legal/swift-packages.json and license texts in
    Scripts/legal/licenses/swift/.
  * Go modules linked into rclone.xcframework: `go list -deps` of the wrapper
    module (EnterSpaceShared/rclone) with the rclone fork substituted for the
    upstream module, license files read from each module directory.
  * Components bundled in the repository: Scripts/legal/manual-components.json.

Usage:
  generate-notices.py            regenerate THIRD_PARTY_NOTICES.txt and the bundled copy
  generate-notices.py --check    verify the committed files match the manifests (no Go, no network)

The manifest fingerprint in the header covers Package.resolved, the wrapper's
go.mod/go.sum and the curated JSON files. `--check` fails when any of them
changed but the notices were not regenerated. Changes inside the rclone fork
repository are not visible here: after bumping the fork, regenerate by hand.

Environment: RCLONE_FORK_DIR (default: ../rclone-fork next to the main checkout),
GENERATE_NOTICES_OFFLINE=1 (default) keeps Go from touching the network.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
LEGAL = os.path.join(ROOT, "Scripts", "legal")
OUT_ROOT = os.path.join(ROOT, "THIRD_PARTY_NOTICES.txt")
OUT_BUNDLE = os.path.join(ROOT, "EnterSpaceShared", "Legal", "ThirdPartyNotices.txt")
RESOLVED = os.path.join(ROOT, "EnterSpace.xcodeproj", "project.xcworkspace",
                        "xcshareddata", "swiftpm", "Package.resolved")
GO_DIR = os.path.join(ROOT, "EnterSpaceShared", "rclone")
MANIFESTS = [
    RESOLVED,
    os.path.join(GO_DIR, "go.mod"),
    os.path.join(GO_DIR, "go.sum"),
    os.path.join(GO_DIR, "scryptcache", "go.mod"),
    os.path.join(LEGAL, "swift-packages.json"),
    os.path.join(LEGAL, "manual-components.json"),
    os.path.join(LEGAL, "go-module-overrides.json"),
]
FP_RE = re.compile(r"^Manifest fingerprint: ([0-9a-f]{64})$", re.M)


def read(path, enc="utf-8"):
    with open(path, "rb") as f:
        return f.read().decode(enc, errors="replace")


def fingerprint():
    h = hashlib.sha256()
    for p in MANIFESTS:
        h.update(os.path.relpath(p, ROOT).encode())
        h.update(b"\0")
        h.update(open(p, "rb").read() if os.path.exists(p) else b"<missing>")
        h.update(b"\0")
    return h.hexdigest()


def check():
    fp = fingerprint()
    bad = False
    for p in (OUT_ROOT, OUT_BUNDLE):
        if not os.path.exists(p):
            print(f"FAIL: {os.path.relpath(p, ROOT)} is missing")
            bad = True
            continue
        m = FP_RE.search(read(p))
        if not m or m.group(1) != fp:
            print(f"FAIL: {os.path.relpath(p, ROOT)} is out of date with the dependency manifests.")
            print("      Run Scripts/legal/generate-notices.py and commit the result.")
            bad = True
    if not bad and read(OUT_ROOT) != read(OUT_BUNDLE):
        print("FAIL: THIRD_PARTY_NOTICES.txt and EnterSpaceShared/Legal/ThirdPartyNotices.txt differ")
        bad = True
    if not bad:
        print("OK: third-party notices match the dependency manifests")
    return 1 if bad else 0


def classify(text, fname=""):
    fl = fname.lower()
    if fl.startswith("patents"):
        return "Patent-grant"
    if fl.startswith("notice"):
        return "NOTICE"
    t = " ".join(text.split()).lower()
    if "apache license" in t and "version 2.0" in t:
        return "Apache-2.0"
    if "mozilla public license" in t:
        return "MPL-2.0"
    if "gnu affero general public license" in t:
        return "AGPL"
    if "gnu lesser general public license" in t:
        return "LGPL"
    if "gnu general public license" in t:
        return "GPL"
    if "permission to use, copy, modify, and/or distribute" in t or "permission to use, copy, modify, and distribute this software for any purpose with or without fee" in t:
        return "ISC"
    if "redistribution and use in source and binary forms" in t:
        if "neither the name" in t or "may be used to endorse" in t:
            return "BSD-3-Clause"
        return "BSD-2-Clause"
    if "permission is hereby granted, free of charge" in t:
        return "MIT"
    if "this is free and unencumbered software" in t:
        return "Unlicense"
    if "creative commons" in t and "cc0" in t:
        return "CC0-1.0"
    return "UNKNOWN"


def swift_section(lines):
    pins = json.load(open(RESOLVED))["pins"]
    meta = json.load(open(os.path.join(LEGAL, "swift-packages.json")))
    problems, flags = [], []
    lines.append("SWIFT PACKAGES (from Package.resolved)")
    lines.append("=" * 72)
    for p in sorted(pins, key=lambda x: x["identity"]):
        ident = p["identity"]
        m = meta.get(ident)
        if not m:
            problems.append(f"Swift package '{ident}' has no entry in Scripts/legal/swift-packages.json")
            continue
        st = p["state"]
        ver = st.get("version") or st.get("branch") or "unversioned"
        lines.append("")
        lines.append(f"{m['name']}  [{m['spdx']}]")
        lines.append(f"  Pinned: {ver} ({st['revision'][:12]})")
        lines.append(f"  Source: {p['location']}")
        lines.append(f"  Copyright: {m['copyright']}")
        lines.append(f"  Use: {m['use']}")
        if m.get("flag"):
            flags.append((m["name"], m["flag"]))
        if m.get("licenseFile"):
            path = os.path.join(LEGAL, "licenses", "swift", m["licenseFile"])
            if not os.path.exists(path):
                problems.append(f"license file missing for {ident}: {path}")
                continue
            lines.append("")
            lines.append("  --- license text ---")
            lines.append(read(path).rstrip())
            lines.append("  --- end ---")
        if m.get("extraLicenseFile"):
            path = os.path.join(LEGAL, "licenses", "swift", m["extraLicenseFile"])
            if not os.path.exists(path):
                problems.append(f"extra license file missing for {ident}: {path}")
            else:
                lines.append("")
                lines.append("  --- additional notices ---")
                lines.append(read(path).rstrip())
                lines.append("  --- end ---")
    return problems, flags


def manual_section(lines):
    data = json.load(open(os.path.join(LEGAL, "manual-components.json")))
    problems, flags = [], []
    lines.append("")
    lines.append("COMPONENTS BUNDLED IN THIS REPOSITORY")
    lines.append("=" * 72)
    for c in data["components"]:
        lines.append("")
        lines.append(f"{c['name']}  [{c['spdx']}]")
        lines.append(f"  Copyright: {c['copyright']}")
        lines.append(f"  Source: {c['source']}")
        lines.append(f"  Use: {c['use']}")
        if c.get("flag"):
            flags.append((c["name"], c["flag"]))
        for key in ("licenseFile", "extraLicenseFile"):
            if c.get(key):
                path = os.path.join(LEGAL, "licenses", "manual", c[key])
                if not os.path.exists(path):
                    problems.append(f"license file missing: {path}")
                    continue
                lines.append("")
                lines.append("  --- license text ---")
                lines.append(read(path, "latin-1" if c[key] == "unrar.txt" else "utf-8").rstrip())
                lines.append("  --- end ---")
    return problems, flags


def go_env(tmp, fork):
    env = dict(os.environ)
    env.setdefault("GOTOOLCHAIN", "local")
    env["GOFLAGS"] = "-mod=mod"
    if os.environ.get("GENERATE_NOTICES_OFFLINE", "1") == "1":
        env["GOPROXY"] = "off"
    env["CGO_ENABLED"] = "1"
    return env


def go_modules(fork):
    """Return {path@version: dir} for modules linked on iOS/macOS (union)."""
    tmp = tempfile.mkdtemp(prefix="es-notices-")
    link = os.path.join(tmp, "fork")
    os.symlink(fork, link)  # the real path contains spaces, which go.mod cannot hold
    mod = read(os.path.join(GO_DIR, "go.mod"))
    mod = mod.replace("=> ../../../rclone-fork", f"=> {link}")
    shim = os.path.join(fork, "third_party", "sddl-shim")
    if os.path.isdir(shim) and "cloudsoda/sddl =>" not in mod:
        # The fork's own go.mod replaces the LGPL sddl module with this in-tree MIT stand-in;
        # a replace in a dependency's go.mod does not apply to the wrapper, so mirror it here.
        mod += f"\nreplace github.com/cloudsoda/sddl => {link}/third_party/sddl-shim\n"
    open(os.path.join(tmp, "go.mod"), "w").write(mod)
    open(os.path.join(tmp, "go.sum"), "w").write(read(os.path.join(GO_DIR, "go.sum")))
    found = {}
    for goos in ("ios", "darwin"):
        env = go_env(tmp, fork)
        env["GOOS"], env["GOARCH"] = goos, "arm64"
        out = subprocess.run(
            ["go", "list", f"-modfile={tmp}/go.mod", "-deps", "-f",
             "{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}", "."],
            cwd=GO_DIR, env=env, capture_output=True, text=True)
        if out.returncode != 0:
            raise SystemExit(f"go list failed ({goos}):\n{out.stderr}")
        for line in out.stdout.splitlines():
            if not line.strip():
                continue
            path, ver, d = line.split("|", 2)
            found[(path, ver)] = d
    return found


LICENSE_NAMES = re.compile(r"^(licen[cs]e|copying|notice|patents|copyright)(\.|$|-)", re.I)


def go_section(lines):
    problems, flags = [], []
    fork = os.environ.get("RCLONE_FORK_DIR") or os.path.abspath(
        os.path.join(ROOT, "..", "..", "rclone-fork"))
    if not os.path.isdir(fork):
        # Worktree layout: ~/Worktrees/<name> next to the main checkout's parent.
        alt = os.path.expanduser(
            "~/Documents/mine/Personal/Apps/Enter Space/rclone-fork")
        fork = alt if os.path.isdir(alt) else fork
    if not os.path.isdir(fork):
        raise SystemExit("rclone fork not found; set RCLONE_FORK_DIR")
    overrides = json.load(open(os.path.join(LEGAL, "go-module-overrides.json")))
    mods = go_modules(fork)
    fork_version = read(os.path.join(fork, "VERSION")).strip()
    lines.append("")
    lines.append("GO MODULES LINKED INTO THE RCLONE LIBRARY (rclone.xcframework)")
    lines.append("=" * 72)
    lines.append(f"Built from the Enter Space rclone fork, based on rclone {fork_version} (MIT).")
    lines.append("The fork's own license (COPYING) and every Go module it links are reproduced below.")
    lines.append("Go standard library and runtime: BSD-3-Clause, Copyright The Go Authors.")

    groups = {}  # normalised text -> {spdx, text, modules[]}
    unresolved = []
    for (path, ver), d in sorted(mods.items()):
        if path.startswith("a.enterspace.invalid") or path == "rcloneServer" or path.startswith("rcloneServer/"):
            continue
        key_ov = overrides.get(path)
        texts = []
        if key_ov and key_ov.get("licenseFile"):
            texts.append((key_ov["licenseFile"], read(os.path.join(LEGAL, "licenses", "go", key_ov["licenseFile"]))))
        elif d and os.path.isdir(d):
            for fn in sorted(os.listdir(d)):
                fp = os.path.join(d, fn)
                if os.path.isfile(fp) and LICENSE_NAMES.match(fn):
                    texts.append((fn, read(fp)))
        if not texts:
            unresolved.append(f"{path}@{ver}")
            continue
        shown_ver = fork_version if path == "github.com/rclone/rclone" else ver
        for fname, text in texts:
            norm = "\n".join(l.rstrip() for l in text.strip().splitlines())
            g = groups.setdefault(norm, {"spdx": classify(text, fname), "modules": []})
            label = f"{path} {shown_ver}" if path != "github.com/rclone/rclone" else f"github.com/rclone/rclone (Enter Space fork) {shown_ver}"
            if path == "github.com/cloudsoda/sddl" and "sddl-shim" in d:
                label = "github.com/cloudsoda/sddl (replaced by Enter Space's own stand-in, third_party/sddl-shim in the rclone fork)"
            if label not in g["modules"]:
                g["modules"].append(label)
    for u in unresolved:
        problems.append(f"no license file found for Go module {u} (add an entry to Scripts/legal/go-module-overrides.json)")
    n = 0
    for norm, g in sorted(groups.items(), key=lambda kv: (kv[1]["spdx"], kv[1]["modules"][0])):
        n += 1
        if g["spdx"] in ("GPL", "AGPL", "LGPL", "UNKNOWN", "MPL-2.0"):
            for m in g["modules"]:
                flags.append((m, g["spdx"]))
        lines.append("")
        lines.append(f"[{g['spdx']}] applies to:")
        for m in sorted(g["modules"]):
            lines.append(f"  - {m}")
        lines.append("")
        lines.append("  --- license text ---")
        lines.append(norm)
        lines.append("  --- end ---")
    lines.append("")
    lines.append(f"({len(mods)} modules scanned, {n} distinct license texts.)")
    return problems, flags


def generate():
    lines = [
        "THIRD-PARTY NOTICES - Enter Space",
        "",
        "Enter Space includes the open-source and third-party software listed below.",
        "Each component is used under its own license, reproduced in full. Names and",
        "logos of cloud services are trademarks of their owners and are used only to",
        "identify compatibility. Enter Space is not affiliated with or endorsed by them.",
        "",
        "Source code for components under the MPL-2.0 is available from the upstream",
        "project named in each entry (the Go module path is its repository address) at",
        "the version listed, and from the developer on request. No LGPL or GPL code is",
        "linked into Enter Space except libgit2, which is GPL-2.0 with its linking",
        "exception (see its entry). SMB support uses a small stand-in written for Enter",
        "Space in place of the LGPL module sddl, so no library under the LGPL is linked.",
        "",
        "Lookup services. Movie and TV details come from TMDB, music details from",
        "MusicBrainz and the Cover Art Archive, and optionally from Discogs. These are",
        "optional features: you register with the service yourself and enter your own",
        "key or token (TMDB and Discogs), or use the service without one (MusicBrainz,",
        "Cover Art Archive), and the service's own terms and privacy policy apply to the",
        "requests you make. Enter Space is not a provider or reseller of those services",
        "and ships no key of its own. This product uses the TMDB API but is not endorsed",
        "or certified by TMDB.",
        "",
        "This file is generated by Scripts/legal/generate-notices.py. Do not edit it by hand.",
        f"Manifest fingerprint: {fingerprint()}",
        "",
    ]
    problems, flags = [], []
    for fn in (swift_section, manual_section, go_section):
        p, f = fn(lines)
        problems += p
        flags += f
    text = "\n".join(lines).rstrip() + "\n"
    if problems:
        print("PROBLEMS:")
        for p in problems:
            print("  -", p)
        raise SystemExit(1)
    os.makedirs(os.path.dirname(OUT_BUNDLE), exist_ok=True)
    for p in (OUT_ROOT, OUT_BUNDLE):
        with open(p, "w", encoding="utf-8") as f:
            f.write(text)
    print(f"wrote {os.path.relpath(OUT_ROOT, ROOT)} and {os.path.relpath(OUT_BUNDLE, ROOT)} ({len(text)//1024} KiB)")
    if flags:
        print("Review these license flags:")
        for name, flag in flags:
            print(f"  - {name}: {flag}")


if __name__ == "__main__":
    if "--check" in sys.argv:
        sys.exit(check())
    generate()
