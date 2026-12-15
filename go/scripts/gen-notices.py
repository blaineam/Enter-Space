#!/usr/bin/env python3
"""Generate THIRD_PARTY_NOTICES.txt for Enter Space Light from go.mod / go.sum.

Lists every Go module linked into the Windows, Linux and Android builds (union of
`go list -deps` for those targets) with its full licence text, read from the
module cache, plus the vendored bazil-fuse and the components named in NOTICE.
The result is also copied to internal/ui/web/licenses.txt so every build serves it
from Settings > About > Open source licenses.

  scripts/gen-notices.py           regenerate
  scripts/gen-notices.py --check   fail if go.mod/go.sum changed without regenerating
                                   (no Go toolchain or network needed)
Set GENERATE_NOTICES_OFFLINE=0 to let Go download missing modules.
"""
import hashlib, os, re, subprocess, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT = os.path.join(ROOT, "THIRD_PARTY_NOTICES.txt")
OUT_UI = os.path.join(ROOT, "internal", "ui", "web", "licenses.txt")
MANIFESTS = ["go.mod", "go.sum", "third_party/bazil-fuse/LICENSE", "NOTICE", "scripts/gen-notices.py"]
FP_RE = re.compile(r"^Manifest fingerprint: ([0-9a-f]{64})$", re.M)
LICENSE_NAMES = re.compile(r"^(licen[cs]e|copying|notice|patents|copyright)(\.|$|-)", re.I)
TARGETS = [("windows", "amd64", "cmount"), ("linux", "amd64", ""), ("android", "arm64", ""), ("darwin", "arm64", "")]


def read(p):
    return open(p, "rb").read().decode("utf-8", errors="replace")


def fingerprint():
    h = hashlib.sha256()
    for m in MANIFESTS:
        h.update(m.encode() + b"\0" + open(os.path.join(ROOT, m), "rb").read() + b"\0")
    return h.hexdigest()


def classify(text, fname=""):
    fl = fname.lower()
    if fl.startswith("patents"): return "Patent-grant"
    if fl.startswith("notice"): return "NOTICE"
    t = " ".join(text.split()).lower()
    if "apache license" in t and "version 2.0" in t: return "Apache-2.0"
    if "mozilla public license" in t: return "MPL-2.0"
    if "gnu affero general public license" in t: return "AGPL"
    if "gnu lesser general public license" in t: return "LGPL"
    if "gnu general public license" in t: return "GPL"
    if "permission to use, copy, modify, and/or distribute" in t or "permission to use, copy, modify, and distribute this software for any purpose with or without fee" in t: return "ISC"
    if "redistribution and use in source and binary forms" in t:
        return "BSD-3-Clause" if ("neither the name" in t or "may be used to endorse" in t) else "BSD-2-Clause"
    if "permission is hereby granted, free of charge" in t: return "MIT"
    if "this is free and unencumbered software" in t: return "Unlicense"
    if "creative commons" in t and "cc0" in t: return "CC0-1.0"
    return "UNKNOWN"


def check():
    fp = fingerprint()
    bad = False
    for p in (OUT, OUT_UI):
        if not os.path.exists(p) or not (m := FP_RE.search(read(p))) or m.group(1) != fp:
            print(f"FAIL: {os.path.relpath(p, ROOT)} is out of date; run scripts/gen-notices.py and commit it")
            bad = True
    if not bad:
        print("OK: third-party notices match go.mod / go.sum")
    return 1 if bad else 0


def modules():
    found = {}
    for goos, goarch, tags in TARGETS:
        env = dict(os.environ, GOOS=goos, GOARCH=goarch, CGO_ENABLED="0" if goos != "android" else "1",
                   GOFLAGS="-mod=mod", GOTOOLCHAIN="local")
        if os.environ.get("GENERATE_NOTICES_OFFLINE", "1") == "1":
            env["GOPROXY"] = "off"
        cmd = ["go", "list", "-deps", "-f", "{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}"]
        if tags: cmd += ["-tags", tags]
        pk = "./mobile" if goos == "android" else "./cmd/esl"
        r = subprocess.run(cmd + [pk], cwd=ROOT, env=env, capture_output=True, text=True)
        if r.returncode != 0:
            raise SystemExit(f"go list failed for {goos}:\n{r.stderr[-2000:]}")
        for line in r.stdout.splitlines():
            if line.strip():
                p, v, d = line.split("|", 2)
                found[(p, v)] = d
    return found


def generate():
    mods = modules()
    groups, unresolved, flags = {}, [], []
    for (path, ver), d in sorted(mods.items()):
        if path == "github.com/blaineam/enter-space/go":
            continue
        texts = []
        if d and os.path.isdir(d):
            for fn in sorted(os.listdir(d)):
                fp = os.path.join(d, fn)
                if os.path.isfile(fp) and LICENSE_NAMES.match(fn):
                    texts.append((fn, read(fp)))
        if not texts:
            unresolved.append(f"{path}@{ver}")
            continue
        label = f"{path} {ver}" if ver else f"{path} (vendored in third_party/)"
        for fn, text in texts:
            norm = "\n".join(l.rstrip() for l in text.strip().splitlines())
            g = groups.setdefault(norm, {"spdx": classify(text, fn), "mods": []})
            if label not in g["mods"]: g["mods"].append(label)
    if unresolved:
        raise SystemExit("no licence file found for: " + ", ".join(unresolved))
    lines = [
        "THIRD-PARTY NOTICES - Enter Space (Windows, Linux and Android)",
        "",
        "Enter Space is free software under the GNU Affero General Public License,",
        "version 3 (see LICENSE). It includes the software below, each under its own",
        "license, reproduced in full. WinFsp (Windows) is used under its FLOSS exception;",
        "see NOTICE. Names and logos of cloud services are trademarks of their owners and",
        "are used only to identify compatibility; Enter Space is not affiliated",
        "with or endorsed by them.",
        "",
        "Source code of this program: https://github.com/blaineam/enter-space",
        "(the tag matching your version). Source for the components below is available",
        "from the upstream project named in each entry (the Go module path is its",
        "repository address) at the version listed.",
        "",
        "Generated by scripts/gen-notices.py. Do not edit by hand.",
        f"Manifest fingerprint: {fingerprint()}",
        "",
        "Go standard library and runtime: BSD-3-Clause, Copyright The Go Authors.",
        f"({len(mods)} modules scanned for Windows, Linux, Android and macOS builds.)",
    ]
    for norm, g in sorted(groups.items(), key=lambda kv: (kv[1]["spdx"], kv[1]["mods"][0])):
        if g["spdx"] in ("GPL", "AGPL", "LGPL", "UNKNOWN", "MPL-2.0"):
            flags += [(m, g["spdx"]) for m in g["mods"]]
        lines += ["", f"[{g['spdx']}] applies to:"] + [f"  - {m}" for m in sorted(g["mods"])]
        lines += ["", "  --- license text ---", norm, "  --- end ---"]
    text = "\n".join(lines) + "\n"
    for p in (OUT, OUT_UI):
        open(p, "w", encoding="utf-8").write(text)
    print(f"wrote THIRD_PARTY_NOTICES.txt and internal/ui/web/licenses.txt ({len(text)//1024} KiB)")
    for m, f in flags: print("review:", m, f)


if __name__ == "__main__":
    sys.exit(check()) if "--check" in sys.argv else generate()
