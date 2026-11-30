#!/usr/bin/env python3
"""Verify a built WebView APK still satisfies the backport's requirements.

Reads the binary AndroidManifest.xml straight out of the APK - no Android SDK, no
dependencies - and checks the things that would silently break the backport if a future
Vanadium release changed shape:

  * package name   (must be the one we asked the build for)
  * minSdkVersion  (must be 29; if Vanadium bumps the target above it and our sed no
                    longer matches, the APK would install on nothing this repo targets)
  * debuggable     (must not be set; a non-official build leaks it)

Exit code 0 on success, 1 with a clear message otherwise.

Usage: verify_apk.py <apk> [--package NAME] [--min-sdk 29]
"""
import argparse
import struct
import sys
import zipfile

ANDROID_NS = "http://schemas.android.com/apk/res/android"

# framework attribute resource IDs we care about
RES_MIN_SDK = 0x0101020C
RES_DEBUGGABLE = 0x0101000F
RES_VERSION_NAME = 0x0101021C


def parse_axml(data: bytes):
    """Return (elements) as a list of (tag, {res_id: value}) plus string lookup."""
    if data[:4] != b"\x03\x00\x08\x00":
        raise SystemExit("verify_apk: not a binary AndroidManifest.xml")
    off = 8
    if struct.unpack_from("<H", data, off)[0] != 0x0001:
        raise SystemExit("verify_apk: no string pool")
    count = struct.unpack_from("<I", data, off + 8)[0]
    flags = struct.unpack_from("<I", data, off + 16)[0]
    strings_start = off + struct.unpack_from("<I", data, off + 20)[0]
    utf8 = bool(flags & 0x100)
    offsets = [struct.unpack_from("<I", data, off + 28 + 4 * i)[0] for i in range(count)]

    def string_at(i: int) -> str:
        p = strings_start + offsets[i]
        if utf8:
            p += 2 if data[p] & 0x80 else 1
            n = data[p]
            if n & 0x80:
                n = ((n & 0x7F) << 8) | data[p + 1]
                p += 1
            p += 1
            return data[p:p + n].decode("utf-8", "replace")
        n = struct.unpack_from("<H", data, p)[0]
        p += 2
        return data[p:p + 2 * n].decode("utf-16-le", "replace")

    # resource map: attribute name index -> resource id
    res_map = {}
    pos = off + struct.unpack_from("<I", data, off + 4)[0]
    while pos + 8 <= len(data):
        ctype, hsize, csize = struct.unpack_from("<HHI", data, pos)
        if csize < 8:
            break
        if ctype == 0x0180:                      # RES_XML_RESOURCE_MAP_TYPE
            n = (csize - hsize) // 4
            for i in range(n):
                res_map[i] = struct.unpack_from("<I", data, pos + hsize + 4 * i)[0]
        pos += csize

    elements = []
    pos = off + struct.unpack_from("<I", data, off + 4)[0]
    while pos + 8 <= len(data):
        ctype, hsize, csize = struct.unpack_from("<HHI", data, pos)
        if csize < 8:
            break
        if ctype == 0x0102:                      # START_ELEMENT
            ext = pos + hsize
            name_idx = struct.unpack_from("<I", data, ext + 4)[0]
            attr_start, attr_size, attr_count = struct.unpack_from("<HHH", data, ext + 8)
            base = ext + attr_start
            attrs = {}
            for k in range(attr_count):
                a = base + k * attr_size
                nm = struct.unpack_from("<I", data, a + 4)[0]
                raw = struct.unpack_from("<I", data, a + 8)[0]
                vtype = data[a + 15]
                value = struct.unpack_from("<I", data, a + 16)[0]
                rid = res_map.get(nm, 0)
                if vtype == 0x03:                # string: prefer the raw string index
                    idx = raw if raw != 0xFFFFFFFF else value
                    val = string_at(idx) if idx < count else ""
                elif vtype == 0x12:              # int boolean
                    val = bool(value)
                else:                            # int dec / hex / reference
                    val = value
                if rid:
                    attrs[rid] = val
                else:
                    attrs[string_at(nm)] = val
            elements.append((string_at(name_idx), attrs))
        pos += csize
    return elements


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("apk")
    ap.add_argument("--package", default=None)
    ap.add_argument("--min-sdk", type=int, default=29)
    args = ap.parse_args()

    with zipfile.ZipFile(args.apk) as z:
        manifest = z.read("AndroidManifest.xml")
    elements = parse_axml(manifest)

    root = next((a for t, a in elements if t == "manifest"), None)
    if root is None:
        print("verify_apk: no <manifest> element", file=sys.stderr)
        return 1

    package = root.get("package")
    min_sdk = None
    for tag, attrs in elements:
        if tag == "uses-sdk" and RES_MIN_SDK in attrs:
            min_sdk = attrs[RES_MIN_SDK]
    if min_sdk is None:
        min_sdk = root.get(RES_MIN_SDK)          # older manifests put it on <manifest>
    app = next((a for t, a in elements if t == "application"), {})
    debuggable = app.get(RES_DEBUGGABLE, False)

    ok = True
    print(f"  package    : {package}")
    print(f"  minSdk     : {min_sdk}")
    print(f"  debuggable : {bool(debuggable)}")

    if args.package and package != args.package:
        print(f"  FAIL: package is {package!r}, expected {args.package!r}", file=sys.stderr)
        ok = False
    if min_sdk != args.min_sdk:
        print(f"  FAIL: minSdk is {min_sdk}, expected {args.min_sdk} - the minSdk sed no "
              f"longer matches Vanadium's patches", file=sys.stderr)
        ok = False
    if debuggable:
        print("  FAIL: APK is debuggable - is_official_build was not honoured",
              file=sys.stderr)
        ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
