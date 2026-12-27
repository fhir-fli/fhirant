#!/usr/bin/env python3
"""Drive the app on the phone through uiautomator, for device checks.

  ui.py dump <out.xml>            print every labelled node and its bounds
  ui.py tap <text> [<out.xml>]    tap the first node whose label contains <text>
  ui.py type <text>               type into the focused field

Labels are Flutter's semantics (text or content-desc). Each dump is saved
to the file named, so every step leaves its screen on disk.
"""
import os
import re
import subprocess
import sys

# The phone: ANDROID_SERIAL when set (as adb reads it), else the OnePlus.
SERIAL = os.environ.get("ANDROID_SERIAL", "3C15B1003EJ00000")


def adb(*args):
    return subprocess.run(["adb", "-s", SERIAL, *args], check=True,
                          capture_output=True, text=True).stdout


def dump(path):
    xml = adb("exec-out", "uiautomator", "dump", "/dev/tty")
    with open(path, "w") as f:
        f.write(xml)
    nodes = []
    for m in re.finditer(r'<node [^>]*?>', xml):
        n = m.group(0)
        label = (re.search(r' text="([^"]*)"', n).group(1)
                 or re.search(r'content-desc="([^"]*)"', n).group(1))
        b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', n)
        if label and b:
            nodes.append((label.replace("&#10;", " | "),
                          tuple(int(x) for x in b.groups())))
    return nodes


def main():
    cmd = sys.argv[1]
    if cmd == "dump":
        for label, b in dump(sys.argv[2]):
            print(f"{label[:100]}\t{b}", flush=True)
    elif cmd == "tap":
        want = sys.argv[1 + 1]
        out = sys.argv[3] if len(sys.argv) > 3 else "/dev/null"
        nodes = dump(out)
        # An exact label first: "Create" must not hit "Create admin account".
        exact = [n for n in nodes if n[0] == want]
        for label, (x1, y1, x2, y2) in exact or nodes:
            if want in label:
                adb("shell", "input", "tap", str((x1 + x2) // 2),
                    str((y1 + y2) // 2))
                print(f"tapped {label[:80]!r}", flush=True)
                return
        sys.exit(f"no node labelled {want!r}")
    elif cmd == "type":
        # One character per call: Gboard on the OnePlus dropped characters
        # from a whole string sent at once (2026-12-04: 24 sent, 3 to 9
        # arrived), and kept every one sent singly.
        for ch in sys.argv[2]:
            adb("shell", "input", "text", "%s" if ch == " " else ch)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
