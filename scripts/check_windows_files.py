# scripts/check_windows_files.py
"""Is every file there that Keepnear's programs need on a PC that has nothing?

python scripts/check_windows_files.py <folder of the built app>

A build machine has much that a new PC has not: the app started there and
said "VCRUNTIME140_1.dll was not found" on a friend's PC (beta.233). Every
.exe / .dll in the folder is looked into: what it needs must lie beside it or
be a part of Windows itself.
"""
import os
import re
import sys

import pefile

# On this machine perhaps, but not a part of Windows.
NOT_WINDOWS = re.compile(r"^(vcruntime|msvcp|msvcr\d|concrt|vcomp|vccorlib|mfc|atl\d|ucrtbased|vcamp|lib|webview2loader|d3dcompiler_47|onnxruntime|directml|python|opengl32sw)", re.I)
API_SET = re.compile(r"^(api|ext)-ms-", re.I)


def needs(path):
    pe = pefile.PE(path, fast_load=True)
    pe.parse_data_directories([pefile.DIRECTORY_ENTRY[n] for n in ("IMAGE_DIRECTORY_ENTRY_IMPORT", "IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT")])
    out = [e.dll.decode().lower() for e in getattr(pe, "DIRECTORY_ENTRY_IMPORT", [])]
    out += [e.dll.decode().lower() for e in getattr(pe, "DIRECTORY_ENTRY_DELAY_IMPORT", [])]
    pe.close()
    return out


def main(top):
    system = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32")
    here = {f.lower() for f in os.listdir(top)}
    bad, looked, windows = [], 0, set()
    for base, _, files in os.walk(top):
        beside = {f.lower() for f in files} | here
        for f in files:
            if not f.lower().endswith((".exe", ".dll")):
                continue
            path = os.path.join(base, f)
            try:
                want = needs(path)
            except pefile.PEFormatError as e:
                print(f"{f}: not looked into ({e})")
                continue
            looked += 1
            for d in want:
                if d in beside or API_SET.match(d):
                    continue
                if NOT_WINDOWS.match(d) or (os.path.isdir(system) and not os.path.exists(os.path.join(system, d))):
                    bad.append(f"{os.path.relpath(path, top)} needs {d}, which is not in the package")
                else:
                    windows.add(d)
    print(f"looked into {looked} programs and libraries; from Windows itself: {', '.join(sorted(windows))}")
    for b in bad:
        print(f"::error::{b}")
    if not looked:
        print("::error::nothing found to look into")
    return 1 if bad or not looked else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
