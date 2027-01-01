#!/usr/bin/env python3
"""Captures the Play screenshots from an emulator, with made-up files and accounts.

    python3 android/tools/screenshots.py --serial emulator-5580 <out-dir>

Installs the debug build, serves a WebDAV folder of invented files from this machine (the
emulator reaches it at 10.0.2.2), adds remotes and drives, runs a real backup twice so the
Time Portal has history, then saves one raw PNG per screen: 01-files, 02-drives, 03-backups,
04-portal, 05-private. tools/frame-screenshots.py puts them in a phone with a headline.
Emulators only: it wipes the app's data.
"""
import argparse, importlib.util, os, re, shutil, socket, subprocess, sys, tempfile, time, urllib.request, xml.etree.ElementTree as ET

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("e2e", os.path.join(here, "..", "..", "scripts", "e2e-android.py"))
e2e = importlib.util.module_from_spec(spec)
spec.loader.exec_module(e2e)  # the device, API and wait helpers; main() is guarded
PKG, DEMO = e2e.PKG, "/storage/emulated/0/Demo"

FILES = {  # server folder -> files (name: text); invented, nothing personal
    "work/Budget 2026.xlsx": "x", "work/Meeting notes.docx": "x", "work/Q3 plan.pdf": "x", "work/Roadmap.pptx": "x",
    "photos/Lisbon/IMG_2041.jpg": "x", "photos/Lisbon/IMG_2042.jpg": "x", "photos/Trail/IMG_2107.jpg": "x",
    "nas/Music/Album.flac": "x", "nas/Backups/laptop.tar": "x", "archive/2019/taxes.pdf": "x",
}
REMOTES = {"Work Drive": "work", "Photos": "photos", "Home NAS": "nas", "Archive": "archive"}


def ui(dev):
    dev.sh("uiautomator dump /data/local/tmp/ui.xml", ok=False)
    try:
        return ET.fromstring(dev.sh("cat /data/local/tmp/ui.xml", ok=False))
    except ET.ParseError:
        return None


def find(dev, pattern):
    """Centre of the first element whose text or description matches."""
    root = ui(dev)
    for n in (root.iter("node") if root is not None else []):
        label = n.get("text") or n.get("content-desc") or ""
        if label and re.fullmatch(pattern, label):
            x1, y1, x2, y2 = map(int, re.findall(r"\d+", n.get("bounds")))
            return (x1 + x2) // 2, (y1 + y2) // 2


def tap(dev, pattern, tries=8):
    for _ in range(tries):
        at = find(dev, pattern)
        if at:
            dev.sh(f"input tap {at[0]} {at[1]}")
            time.sleep(1.5)
            return
        time.sleep(1.5)
    raise SystemExit(f"FAIL: nothing on screen matches {pattern!r}")


def shot(dev, out, name):
    time.sleep(1)
    png = subprocess.run(dev.adb + ["exec-out", "screencap", "-p"], capture_output=True, check=True).stdout
    with open(os.path.join(out, name + ".png"), "wb") as f:
        f.write(png)
    print("saved", name, flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--serial", required=True)
    ap.add_argument("--apk", default=os.path.join(here, "..", "app", "build", "outputs", "apk", "debug", "app-debug.apk"))
    ap.add_argument("out")
    args = ap.parse_args()
    e2e.check(args.serial.startswith("emulator-"), "this wipes app data: emulators only")
    os.makedirs(args.out, exist_ok=True)
    dev = e2e.Device(args.serial)
    dev.booted()
    work = tempfile.mkdtemp(prefix="esl-shots-")
    served = os.path.join(work, "served")
    for rel, text in FILES.items():
        path = os.path.join(served, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text * 1000)
    empty = os.path.join(work, "empty.conf")
    open(empty, "w").close()
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    server = subprocess.Popen(["rclone", "serve", "webdav", served, "--addr", f"127.0.0.1:{port}"],
                              env={**os.environ, "RCLONE_CONFIG": empty}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        e2e.wait(30, "the WebDAV server", lambda: urllib.request.urlopen(f"http://127.0.0.1:{port}/work/Q3%20plan.pdf").status == 200)
        dav = f"http://10.0.2.2:{port}"
        for pkg in (PKG + ".test", PKG):
            dev.run("uninstall", pkg, ok=False)
        dev.run("install", "-r", "-d", args.apk)
        # A tidy status bar and a phone-sized screen.
        dev.sh("settings put global sysui_demo_allowed 1", ok=False)
        for c in ("enter", "clock -e hhmm 0941", "battery -e level 100 -e plugged false", "network -e wifi show -e level 4 -e fully true",
                  "notifications -e visible false", "bars -e mode transparent"):
            dev.sh("am broadcast -a com.android.systemui.demo -e command " + c, ok=False)
        dev.sh(f"appops set {PKG} MANAGE_EXTERNAL_STORAGE allow")
        dev.sh(f"pm grant {PKG} android.permission.POST_NOTIFICATIONS", ok=False)
        dev.launch()
        api = e2e.API(dev)
        e2e.wait(90, "the engine", api.connect)
        for name, folder in REMOTES.items():
            api.call("POST", "/api/remotes/config", {"name": name, "type": "webdav", "parameters": {"url": f"{dav}/{folder}", "vendor": "rclone"}})
        for name in ("Work Drive", "Photos", "Home NAS"):
            api.call("POST", "/api/mounts", {"name": name, "remote": name + ":", "mountPoint": "", "autoMount": True, "readOnly": False})
        # A real backup, twice, so the Time Portal has a past to browse.
        src = DEMO + "/Phone"
        dev.sh(f"rm -rf {DEMO}; mkdir -p '{src}/Documents' '{src}/Pictures/Camera'")
        for n in ("Resume.pdf", "Boarding pass.pdf", "Lease.pdf"):
            dev.sh(f"printf 'v1' > '{src}/Documents/{n}'")
        for n in range(1, 7):
            dev.sh(f"printf photo{n} > '{src}/Pictures/Camera/IMG_{3000 + n}.jpg'")
        job = api.call("POST", "/api/jobs", {"name": "Phone backup", "kind": "sync", "enabled": True, "source": src,
                                             "dest": "Archive:Backup/Phone", "triggers": {"daily": "02:30"},
                                             "backup": {"template": "folder", "retentionDays": 30, "excludeGroups": ["system", "temp"]}})
        api.run_job(job["id"])
        time.sleep(1.2)
        dev.sh(f"printf 'v2 changed' > '{src}/Documents/Resume.pdf'; rm -f '{src}/Documents/Lease.pdf'; printf new > '{src}/Pictures/Camera/IMG_3007.jpg'")
        api.run_job(job["id"])
        api.call("POST", "/api/jobs", {"name": "Photos to Archive", "kind": "copy", "enabled": True, "source": src + "/Pictures",
                                       "dest": "Archive:Pictures", "triggers": {"daily": "03:00"}})

        # 01 Files app, with the drives in its list.
        dev.sh("am start -a android.intent.action.OPEN_DOCUMENT -t '*/*'")
        time.sleep(3)
        tap(dev, r"(?i)show roots|open drawer|navigate up", 4) if find(dev, r"(?i)show roots|open drawer") else None
        tap(dev, r"Work Drive")
        shot(dev, args.out, "01-files")
        dev.sh("input keyevent KEYCODE_BACK; input keyevent KEYCODE_BACK; input keyevent KEYCODE_BACK")

        dev.launch()
        time.sleep(3)
        for tabname, shotname in (("Drives", "02-drives"), ("Syncs & Backups", "03-backups"), ("Time Portal", "04-portal")):
            tap(dev, re.escape(tabname))
            if shotname == "04-portal":
                time.sleep(3)
            shot(dev, args.out, shotname)
        dev.sh("input swipe 950 300 100 300")  # the tab row scrolls: Settings is past the edge
        time.sleep(1)
        tap(dev, "Settings")
        shot(dev, args.out, "05-private")
        print("done: check every image before framing them.")
    finally:
        server.terminate()
        dev.sh("am broadcast -a com.android.systemui.demo -e command exit", ok=False)
        dev.sh(f"rm -rf {DEMO}", ok=False)
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
