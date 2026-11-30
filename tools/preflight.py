#!/usr/bin/env python3
"""Preflight: check a Vanadium release against everything this backport depends on.

Runs in seconds against a shallow clone - no Chromium, no build - so a shape change is
caught before a ten-hour build is spent on it.

Usage: preflight.py <vanadium-tag> [--workdir DIR]
Exit:  0 = safe to build, 1 = something we rely on changed.
"""
import argparse
import os
import pathlib
import subprocess
import sys

REPO = "https://github.com/GrapheneOS/Vanadium"

# name -> (how to find it, what breaks if it is gone)
CHECKS = []


def check(name, ok, detail, consequence):
    CHECKS.append((name, ok, detail, consequence))
    return ok


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("tag")
    ap.add_argument("--workdir", default=None)
    args = ap.parse_args()

    work = pathlib.Path(args.workdir or f"/tmp/vanadium-{args.tag}")
    if not (work / ".git").exists():
        subprocess.run(["git", "clone", "-q", "--depth", "1", "--branch", args.tag,
                        REPO, str(work)], check=True)

    patches = work / "patches"
    patch_files = sorted(patches.glob("*.patch")) if patches.is_dir() else []
    text = "\n".join(p.read_text(errors="ignore") for p in patch_files)

    check("patch set present", bool(patch_files),
          f"{len(patch_files)} patches", "nothing to apply")

    min_sdks = sorted({line.split("=")[-1].strip()
                       for line in text.splitlines()
                       if "min_sdk_version =" in line})
    check("min_sdk_version present", bool(min_sdks),
          f"values: {', '.join(min_sdks) or 'none'}",
          "our minSdk lowering would silently do nothing")

    check("webview target", "vanadium_webview_apk" in text,
          "vanadium_webview_apk", "ninja would have no target to build")
    check("config target", "vanadium_config_apk" in text,
          "vanadium_config_apk", "the optional config package would not build")

    check("config parser", "hasSigningCertificate(" in text,
          "VanadiumConfParser call site",
          "our Android 10/11 NPE guard would have nothing to wrap")

    args_gn = work / "args.gn"
    args_text = args_gn.read_text() if args_gn.is_file() else ""
    for key, why in (
        ("system_webview_package_name", "the package name override would be ignored"),
        ("config_apk_certdigest", "the config signer binding would be ignored"),
        ("is_official_build", "a non-official build ships debuggable"),
    ):
        check(f"args.gn: {key}", key in args_text, key, why)

    gclient = work / ".gclient"
    gc_text = gclient.read_text() if gclient.is_file() else ""
    for hook in ("tools/filter_lists/filter_list_download.py",
                 "tools/common/apply_subprojects_patches.py",
                 "subprojects_patches"):
        check(f".gclient hook: {hook}", hook in gc_text, hook,
              "our path rebase would miss it and runhooks would fail")

    for sub in ("subprojects_patches/v8", "subprojects_patches/third_party/search_engines_data"):
        check(f"subproject: {sub}", (work / sub).is_dir(), sub,
              "the v8 patches (DrumBrake on Android) would not be applied")

    width = max(len(n) for n, *_ in CHECKS)
    failed = []
    print(f"Vanadium {args.tag}\n")
    for name, ok, detail, consequence in CHECKS:
        print(f"  {'OK  ' if ok else 'FAIL'}  {name:<{width}}  {detail}")
        if not ok:
            failed.append((name, consequence))

    if failed:
        print("\nThis release changed something the backport relies on:\n")
        for name, consequence in failed:
            print(f"  - {name}: {consequence}")
        print("\nReview build.sh before building.")
        return 1
    print("\nAll backport dependencies intact - safe to build.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
