# Vanadium WebView backport to Android 10+ (API 29)

This is the repository's only recipe; the earlier ungoogled-chromium branches have been
retired.

## What this is

Instead of maintaining ~90 hand-ported patches against ungoogled-chromium, this branch
builds **GrapheneOS's Vanadium patch set directly** on stock Chromium, with the minimum
SDK lowered from 34 to 29.

Vanadium is not GrapheneOS-exclusive: its WebView is a standalone package
(`app.vanadium.webview`, no Trichrome library — confirmed in their `args.gn`, which has no
Trichrome targets at all). The only thing locking it to Android 14+ is three lines in their
own build targets:

```
patches/0022-Add-a-new-config-like-apk-target-for-building.patch:  +    min_sdk_version = 34
patches/0024-Add-dedicated-browser-target-for-Vanadium.patch:      +    min_sdk_version = 34
patches/0025-Add-dedicated-webview-target-for-Vanadium.patch:      +      min_sdk_version = 34
```

All three are already changed to `29` in `vanadium/patches/` on this branch. Nothing else
in their 304-patch series hardcodes an SDK level.

## The config APK (patches 0022 / 0024) is not needed

`0022` adds `vanadium/android_config/` — a **resources-only** APK
(`android:hasCode="false"`, no code, no shared library) that GrapheneOS uses to share
config between Vanadium apps. The WebView target does not reference it: patch `0025`
contains no `config_apk` / `vanadium_config` dependency.

The Magisk module proves the same thing from the other end — it ships only
`VanadiumWebView.apk` plus `Overlay/WebViewOverlay29.apk`, an RRO that whitelists
`app.vanadium.webview` in `config_webview_packages.xml`. No config APK.

So the script skips `0022` (config APK) and `0024` (browser target) by default and builds
only the WebView. It cannot be "folded into" the WebView APK because it is a separate
package by design — it is simply unnecessary here.

## Vanadium's own build plumbing (all of it, audited)

Their repo carries more than `patches/`. Everything is now wired:

| Piece | Handling |
|---|---|
| `patches/` (304) | `git am` in numeric order, nothing skipped |
| `subprojects_patches/v8` (4) | applied by **their** hook to `src/v8` — mandatory, without 0001 the build asserts on DrumBrake |
| `subprojects_patches/third_party/search_engines_data/resources` (3) | same hook, target is `src/third_party/search_engines_data/**resources**` (a separate repo) |
| `.gclient` hooks (23) | vendored verbatim with paths rebased under `vanadium/`; includes the ~20 adblock filter-list downloads that the config APK embeds |
| `tools/common/apply_subprojects_patches.py`, `tools/filter_lists/filter_list_download.py` | vendored; skips `[tmp]`/`[upstream]` patches that no longer apply, exactly as upstream does |
| `args.gn` | vendored, with minSdk 29 + ThinLTO/CFI/siso overrides |
| `generate-release` | signing only; confirms the artifact is `VanadiumWebView.apk` |
| `checkout_pgo_profiles` | `True` upstream, `False` here — PGO is unused with `is_official_build = false` and saves ~1.5 GB |

Order matters and now matches upstream: `gclient sync --nohooks` → `git am` the main
series → `gclient runhooks` (subproject patches + filter lists, which need
`src/vanadium/android_config/` to exist first) → `gn gen` → ninja.

## Why this can work

* Chromium 158 itself supports API 29 — the other branch proves it: 32 Vanadium patches
  compiled and produced a working `minSdk 29` WebView.
* Vanadium's patches are mostly feature-flag defaults and feature removals, not API-30+
  platform code. Chromium guards platform APIs with `SDK_INT` checks.
* 138 of the patches create their own `vanadium/chromium_src/` overlay files, so no
  separate GrapheneOS checkout is needed — the patch series is self-contained.

## What to expect to break

1. **GrapheneOS-only features** — e.g. their coarse-location API added around 157. Those
   patches compile but the feature is inert on stock Android. If one fails to compile,
   skip it with `SKIP_PATCHES="0016 0022 0024 ..."`; nothing of value is lost on a
   non-GrapheneOS device.
2. **Runtime on API 29/30** — features that call newer platform APIs may misbehave even
   though the app installs. Test on the device before trusting it.
3. **`vanadium_webview_apk` target** — if their dedicated target needs the config APK
   plumbing, the script falls back to Chromium's stock `system_webview_apk`, which carries
   the same patches.

## Build

```
export PATH=$PWD/depot_tools:$PATH
./build-vanadium.sh                                  # arm64, Vanadium 159.0.8154.58
SKIP_PATCHES="" ./build-vanadium.sh                  # apply everything, incl. config APK
TARGET=system_webview_apk ./build-vanadium.sh        # stock WebView target
```

The script clones Chromium at the tag Vanadium targets, applies `vanadium/patches/*.patch`
in numeric order with `git am`, writes `vanadium/args.gn` plus the minSdk-29 overrides into
`out/Default/args.gn`, then builds.

## Bumping to a newer Vanadium

**Fully automatic.** `watch-vanadium.yml` polls GrapheneOS/Vanadium every 6 hours. Before
dispatching it runs `tools/preflight.py` against the new tag — a shallow clone and a few
grep-level checks, seconds rather than hours — which verifies that the release still
carries everything the backport depends on: the `min_sdk_version` line, both build
targets, the `hasSigningCertificate()` call site, the three `args.gn` keys, the three
`.gclient` hooks and both subproject patch directories. If anything is missing it opens an
issue titled *"Vanadium &lt;tag&gt; needs a backport review"* with the report and does **not**
build. When a
release newer than the last one we published appears, it dispatches the build with
`vanadium_tag` set to that release, and the build publishes the release itself. It skips
when a release for that version already exists or when a build is already in flight, so it
cannot pile up jobs. Note GitHub pauses scheduled workflows in repositories with no other
activity for 60 days.

**One click.** Run *release build* → Run workflow with `vanadium_tag` set to
the new Vanadium release (e.g. `159.0.8154.33.0`). The build clones GrapheneOS/Vanadium at
that tag, copies its patch set, subproject patches, `args.gn` and tools, regenerates
`.gclient` with the hook paths rebased under `vanadium/`, lowers minSdk, and builds. Nothing
to commit. Leave `vanadium_tag` empty to build from the vendored copy instead.

**Guards.** These report problems but do **not** fail the build by default — a working
recipe must not be turned red by a check. Set `STRICT_VERIFY=1` to make them fatal.

| Guard | Fails when |
|---|---|
| minSdk sed | no patch carries `min_sdk_version` at all, or 34 survives the rewrite |
| `verifyPackage` fixup | the method body no longer matches upstream |
| `gn gen` | an argument we set disappeared or conflicts |
| `tools/verify_apk.py` | the produced APK is not minSdk 29, not the expected package, or is debuggable |

With `STRICT_VERIFY=1` any of these aborts the build; otherwise the log carries a
`::warning::` line and the build continues.

That last one is the important one: it inspects the finished APK's binary manifest, so a
silent change in Vanadium's patches cannot ship an APK that installs nowhere.

## Bumping manually (vendored copy)



```
git -C vanadium-src fetch --depth 1 origin <new-tag>
rm -rf vanadium/patches && cp -a vanadium-src/patches vanadium/
sed -i 's/min_sdk_version = 34/min_sdk_version = 29/' vanadium/patches/002[245]-*.patch
VANADIUM_VERSION=<new-tag> ./build-vanadium.sh
```

That is the entire maintenance burden — no hand-porting.

## History

This repository previously carried a second recipe on `master` / `experimental-webview-158`:
official Chromium + ungoogled-chromium's patch set + Vanadium hardening + Bromite/Cromite
patches, hand-ported. It built a working `minSdk 29` WebView but required rebasing ~70-90
patches on every Chromium release. It has been retired in favour of this recipe, which
needs no patch maintenance. A git bundle of those branches is kept outside the repository.

## Experimental branch: `experimental-privacy`

Not merged into `master`. Four changes on top of the stock recipe:

1. **`use_official_google_api_keys = false`** — Google's official API keys are not
   compiled into the binary. Vanadium does not set this, so `master` embeds them.
2. **Domain substitution** — ungoogled-chromium's tooling and lists (version-matched to
   Chromium 159.0.8154.58), vendored under `tools/domain_substitution/`, applied after
   patching. Google hostnames in the ~17k listed files are rewritten to `qjz9zk`
   placeholders so they cannot resolve.
3. **`enable_mdns = true`** — WebRTC local-IP obfuscation forced on, so ICE candidates
   carry `.local` names instead of LAN addresses. RTCPeerConnection stays available;
   disabling it outright (ungoogled's approach) breaks WebView apps that use calls.
4. **`enable_arcore`, `enable_vr`, `enable_remoting` = false** — attack surface a WebView
   never uses.

Deliberately not taken from /e/OS Browser: its patch stack is written against Cromite and
would have to be re-ported on every Vanadium bump. Their `is_cfi=false` and
`enable_mdns=false` are not copied either — we keep CFI on and mDNS on.

## Experimental branch: `experimental-siso`

Branched from `experimental-privacy`, one variable changed:

- **`use_siso = true`** — exactly Vanadium's setting, so `autoninja` routes to siso
  instead of ninja. Nothing else in the build changes; `use_remoteexec` stays unset, as
  in Vanadium's args.

Plus a read-only check right after `gn gen` that greps the generated ninja files for
`fsanitize=cfi`, so a build log states whether CFI actually reached the compiler rather
than merely being configured. It prints and continues either way.

The point of the branch is measurement: compare `part-01` duration against the same part
on `experimental-privacy`. Same tree, same runner, one flag different.

## Branch state

`experimental-privacy` and `experimental-siso` have been promoted into `master`: domain
substitution, the privacy args and siso are now the default recipe. The two branches are
kept as history.
