# Vanadium WebView — backport for Android 10+ (API 29)

[![Latest release](https://img.shields.io/github/v/release/callmebroda/privacy-webview?label=latest%20release)](https://github.com/callmebroda/privacy-webview/releases)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE.md)
[![Chromium](https://img.shields.io/badge/chromium-159.0.8154-blue)](https://github.com/GrapheneOS/Vanadium)

> [!CAUTION]
> **Unofficial, unsupported, personal build. Read this first.**
>
> - **Not affiliated with GrapheneOS.** This is not an official Vanadium release and is
>   not endorsed or supported by the GrapheneOS project. Do not report problems here
>   upstream.
> - **Backport, not a supported configuration.** It rebuilds Vanadium's own sources with
>   `min_sdk_version` lowered from 34 to **29**. GrapheneOS does not support that; bugs
>   found here are ours, not theirs.
> - **CFI and ThinLTO are enabled**, matching Vanadium's own build configuration. Only
>   `siso` (a build front-end) is disabled, which has no effect on the shipped binary.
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
| Chromium | `chromium.googlesource.com/chromium/src.git` @ `159.0.8154.58` |
| Main patches | `GrapheneOS/Vanadium` `patches/` — 313 applied |
| Subproject patches | `subprojects_patches/` — v8 (4) + search engines (3), applied by Vanadium's own gclient hook |
| Hooks | Vanadium's `.gclient` — 21 filter-list downloads + subproject patcher |
| Build args | Vanadium's `args.gn`, plus the privacy additions listed below |
| minSdk | 34 → **29** (three lines in their patches) |
| Targets | `vanadium_webview_apk` + `vanadium_config_apk` |

### Additions beyond Vanadium's own recipe

- **Domain substitution** — ungoogled-chromium's tooling and version-matched lists are
  vendored under `tools/domain_substitution/` and applied after the gclient hooks, so
  Google hostnames baked into the source are rewritten to `qjz9zk` placeholders and
  cannot resolve. Build-time `.py` scripts are excluded: they never ship, and several
  validate data that cannot be substituted.
- **`use_official_google_api_keys = false`** — Google's official API keys are not compiled
  in.
- **`enable_mdns = true`** — WebRTC local-IP obfuscation forced on, so ICE candidates
  carry `.local` names instead of LAN addresses.
- **`enable_arcore`, `enable_vr`, `enable_remoting` = false** — attack surface a WebView
  never uses.
- **`use_siso = true`** — Vanadium's own setting; `autoninja` routes to siso. Measured at
  ~20% off the wall-clock build time on the 4-core runner (four parts instead of six).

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

Verified working on Android 11 (API 30), arm64: the provider loads, pages render, no crash.
Safe Browsing is disabled and the user agent is reduced, both observable from a page.

## Known limitations

- **arm64 only.** No 32-bit build is produced.
- **WebRTC is available.** `RTCPeerConnection` is not disabled, because doing so breaks
  WebView apps that use calls. mDNS obfuscation is forced on, so ICE candidates carry
  `.local` names rather than LAN addresses, but Vanadium's "most private IP handling"
  policy is a Chrome preference and never reaches a WebView — official Vanadium included.
- **Domain substitution can break a page that expects a Google endpoint to resolve.** That
  is the point of it; a hosts-based blocker or the config package are the alternatives if
  you hit one.
- **Browser-only Vanadium features are absent.** Do Not Track, Global Privacy Control, the
  WebRTC toggle and the ad-block UI all live in `chrome/`, which a WebView build never
  compiles.
- **Content blocking needs the optional config package**, or a hosts-based blocker such as
  AdAway covering the same ground.
- **Selecting a non-system WebView provider needs root** plus a `config_webview_packages.xml`
  overlay; there is no installer UI for it.
