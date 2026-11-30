# Vanadium WebView — backport for Android 10+ (API 29)

> [!CAUTION]
> **Unofficial, unsupported, personal build. Read this first.**
>
> - **Not affiliated with GrapheneOS.** This is not an official Vanadium release and is
>   not endorsed or supported by the GrapheneOS project. Do not report problems here
>   upstream.
> - **Backport, not a supported configuration.** It rebuilds Vanadium's own sources with
>   `min_sdk_version` lowered from 34 to **29**. GrapheneOS does not support that; bugs
>   found here are ours, not theirs.
> - **Weakened hardening.** ThinLTO, CFI and siso are disabled so the build fits a
>   4-core / 16 GB CI runner. CFI is a real security mitigation — its absence is a
>   deliberate trade-off, not an oversight.
> - **No support, no warranty, no issue triage.** Issues are disabled on purpose.
> - **Written with AI assistance.** The build scripts, the backport fixups and this
>   documentation were produced with an AI assistant and validated only by CI runs and
>   on-device testing. They have not been reviewed by a human security engineer. Treat
>   the output accordingly.
> - **Sign it yourself.** Release artifacts are not signed with a key you control. Sign
>   before installing, and never redistribute a debug-signed APK.

## What this is

A reproducible way to run **Vanadium's WebView** — GrapheneOS's privacy and
security-hardened Chromium — on devices that are *not* running GrapheneOS, down to
Android 10.

Rather than hand-porting a patch set every Chromium release, this repository takes
Vanadium's own sources and rebuilds them with a lower minimum SDK. Staying current means
copying their patches and rebuilding; there is no patch maintenance.

| Piece | Source |
|---|---|
| Chromium | `chromium.googlesource.com/chromium/src.git` @ `158.0.8127.92` |
| Main patches | `GrapheneOS/Vanadium` `patches/` — 304 applied, none skipped |
| Subproject patches | `subprojects_patches/` — v8 (4) + search engines (3), applied by Vanadium's own gclient hook |
| Hooks | Vanadium's `.gclient` — 21 filter-list downloads + subproject patcher |
| Build args | Vanadium's `args.gn`, unchanged except: `use_thin_lto`, `is_cfi`, `use_cfi_cast`, `use_siso` = false |
| minSdk | 34 → **29** (three lines in their patches) |
| Targets | `vanadium_webview_apk` + `vanadium_config_apk` |

## Backport fixups

Two changes are required for Android 10/11, neither of which exists upstream:

1. **Config-package signature check.** `VanadiumConfParser.verifyPackage()` calls
   `PackageManager.hasSigningCertificate()`, which on Android 10/11 throws
   `NullPointerException` inside `PackageManagerService` when the queried package is
   absent — and that NPE crosses the binder, killing WebView provider init. The call is
   wrapped so a missing or unreadable package means "unverified", not "crash".
2. **Config signer binding.** `config_apk_certdigest` is set to the certificate that signs
   the config APK, so only that key's config package is trusted.

## Signing — do this before installing

**The APKs attached to releases are signed with Chromium's public test key, not with a
private key.** That is fine for CI but not for real use: anyone can produce an APK with
that same key, so treat the downloaded file as untrusted input. Re-sign it with a key you
control before it goes near a device:

```
apksigner sign --ks your.jks --ks-key-alias youralias \
    --in VanadiumWebView64_arm64.apk --out VanadiumWebView64-signed.apk
apksigner sign --ks your.jks --ks-key-alias youralias \
    --in VanadiumConfig_arm64.apk    --out VanadiumConfig-signed.apk
apksigner verify --print-certs VanadiumWebView64-signed.apk
```

If you use the optional config package, sign **both** with the same key and set
`CONFIG_APK_CERTDIGEST` to that certificate's SHA-256 before building — otherwise the
WebView treats the config package as unverified and ignores it.

Verify the download against `sha256sums.txt` first, and uninstall any previous build
signed with a different key.

## Build

```
./build.sh --arch arm64 --target webview_target        # full build
./build.sh --prepare-only --arch arm64                 # fetch, patch, configure only
WEBVIEW_PACKAGE_NAME=org.example.webview ./build.sh    # custom package name
```

See [VANADIUM-BACKPORT.md](VANADIUM-BACKPORT.md) for the full recipe, what is deliberately
not built, and the procedure for bumping to a new Vanadium release.

CI runs on tag push (`[0-9]+.[0-9]+.[0-9]+.[0-9]+-[0-9]+`) or manually via
`workflow_dispatch`, chained across parts because a WebView build does not fit in one job.

## Install

Two APKs are produced:

- `VanadiumWebView64_arm64.apk` — the WebView provider (published as `.apk.zst`; run
  `zstd -d` first, then `sha256sum -c sha256sums.txt`)
- `VanadiumConfig_arm64.apk` — Vanadium's config package (filter lists, feature flags);
  **optional**, the WebView runs without it using compiled-in defaults

Sign both with your own key before installing (the config package must carry the
certificate whose digest is baked in, otherwise it is ignored). Selecting a non-system
WebView provider requires root and a `config_webview_packages.xml` overlay. Uninstall any
previous build signed with a different key first.

## Status

Verified working on Android 11 (API 30), arm64: provider loads, pages render, no crash.
Safe Browsing is disabled and the UA is reduced, both observable from a page.

Known limitations, by design:

- Browser-only Vanadium features do not exist here — DNT, Global Privacy Control, the
  WebRTC IP-handling toggle and adblock UI live in `chrome/`, which a WebView build does
  not compile.
- CFI and ThinLTO are off (see above).
- Content blocking requires the optional config package; a hosts-based blocker such as
  AdAway covers the same ground without it.
