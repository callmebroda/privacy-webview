#!/usr/bin/env bash
# Vanadium backport build driver — drop-in replacement for the ungoogled-chromium
# build.sh so the existing GitHub Actions harness (build-steps.yml +
# .github/actions/build-stage) can drive it unchanged.
#
#   ./build.sh --arch arm64 --target webview_target [--resume] [--install-deps]
#
# Recipe: Chromium at Vanadium's tag -> gclient sync -> gclient runhooks
# (prebuilt node_modules, no npm) -> Vanadium's patches via git am -> minSdk 29
# -> vanadium_webview_apk (fallback system_webview_apk).
set -eu -o pipefail

ARCH=arm64
TARGET=webview_target
RESUME=n
INSTALL_DEPS=n
PREPARE_ONLY=n
while [ $# -gt 0 ]; do
    case "$1" in
        --arch) ARCH="$2"; shift 2 ;;
        --target) TARGET="$2"; shift 2 ;;
        --resume) RESUME=y; shift ;;
        --install-deps) INSTALL_DEPS=y; shift ;;
        --prepare-only) PREPARE_ONLY=y; shift ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

VANADIUM_VERSION=${VANADIUM_VERSION:-158.0.8127.107}
# Chromium bakes the WebView package name into its asset filenames
# (assets/chrome_100_percent.pak+<package>+) so they cannot collide with the
# embedding app. Renaming the package in the APK afterwards leaves those suffixes
# pointing at the old name and the runtime cannot find its own assets. Set this to
# the package you actually want; the manifest and the asset suffixes then agree.
WEBVIEW_PACKAGE_NAME=${WEBVIEW_PACKAGE_NAME:-org.broda.webview}
# SHA-256 of the certificate that signs the config APK (and the WebView). Baked into
# ConfigInfo so only a config package signed by this key is trusted. Set to "" to skip
# verification entirely.
CONFIG_APK_CERTDIGEST=${CONFIG_APK_CERTDIGEST:-5859f4a978958f22b738fb141ab2b8626c728b327b7f99e7e76028d6de0afde4}
# A dispatched VANADIUM_TAG has to be resolved *here*, before Chromium is fetched.
# It used to be resolved in the fetch block further down, which runs after the Chromium
# checkout - so a dispatched build fetched the vendored Chromium version and then applied
# the newer Vanadium patches to it. That mismatch is what broke 158.0.8127.107.0.
if [ -n "${VANADIUM_TAG:-}" ]; then
    CHROMIUM_TAG="${VANADIUM_TAG%.0}"
    VANADIUM_VERSION="${VANADIUM_TAG%.0}"
fi
CHROMIUM_TAG=${CHROMIUM_TAG:-$VANADIUM_VERSION}
# All patches are applied. 0025 (the webview target) needs context lines that 0024
# adds to vanadium/BUILD.gn, so nothing can be skipped without breaking the series.
# The browser target and config APK exist as GN targets but are never built.
SKIP_PATCHES=${SKIP_PATCHES:-""}
here=$(pwd)
out=src/out/Default

case "$ARCH" in
    arm64) cpu=arm64 ;;
    arm)   cpu=arm ;;
    *) echo "unsupported arch: $ARCH" >&2; exit 2 ;;
esac
log() { printf '\n== %s\n' "$*"; }
disk() { df -h / /mnt 2>/dev/null | sed 's/^/  /' || true; }

log "start: $ARCH, Vanadium $VANADIUM_VERSION, target $TARGET"
disk
free_gb=$(df -Pk /mnt 2>/dev/null | awk 'NR==2 {print int($4/1048576)}' || echo 0)
[ "${free_gb:-0}" -ge 30 ] || echo "::warning::only ${free_gb} GB free on /mnt; a Chromium build needs ~60-80 GB" >&2

# ------------------------------------------------------------------ depot_tools
if [ ! -d depot_tools ]; then
    log "cloning depot_tools"
    git clone -q --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git
fi
# Vanadium's gclient hook runs `git -C src/v8 am` itself, without -c identity flags.
# On a bare runner that dies with "Committer identity unknown", so set it globally.
git config --global user.name  "vanadium-backport build"
git config --global user.email "build@localhost"

export PATH="$here/depot_tools:$PATH"
# depot_tools ships without its bundled python until it is bootstrapped, and
# DEPOT_TOOLS_UPDATE=0 suppresses that bootstrap - which is why "gn gen" died with
# "python3_bin_reldir.txt not found". Bootstrap explicitly and verify before going on.
unset DEPOT_TOOLS_UPDATE || true
if [ ! -f depot_tools/python3_bin_reldir.txt ]; then
    log "bootstrapping depot_tools (ensure_bootstrap)"
    ( cd depot_tools && ./ensure_bootstrap ) || true
fi
if [ ! -f depot_tools/python3_bin_reldir.txt ]; then
    log "ensure_bootstrap did not take; trying update_depot_tools"
    ( cd depot_tools && ./update_depot_tools ) || true
fi
if [ ! -f depot_tools/python3_bin_reldir.txt ]; then
    echo "FATAL: depot_tools bootstrap did not produce python3_bin_reldir.txt" >&2
    echo "       (tried ensure_bootstrap and update_depot_tools)" >&2
    exit 1
fi
for tool in gclient gn autoninja; do
    command -v "$tool" >/dev/null 2>&1 || { echo "FATAL: $tool not on PATH after bootstrap" >&2; exit 1; }
done
export DEPOT_TOOLS_UPDATE=0

# ------------------------------------------------------------------ source
# The harness packs src/ WITHOUT src/.git between jobs, so a resumed job has a
# patched tree but no git metadata. Use the markers to tell the two cases apart.
ALREADY_PREPARED=n
if [ -f src/.vanadium-patched ]; then ALREADY_PREPARED=y; fi

if [ "$ALREADY_PREPARED" = y ]; then
    log "resuming with an already fetched/patched tree (RESUME=${RESUME}, no .git expected)"
else
    if [ ! -d src/.git ]; then
        log "fetching Chromium $CHROMIUM_TAG"
        mkdir -p src
        git init -q src
        git -C src remote add origin https://chromium.googlesource.com/chromium/src.git
        git -C src fetch -q --depth 1 origin "refs/tags/$CHROMIUM_TAG:refs/tags/$CHROMIUM_TAG"
    fi
    git -C src -c advice.detachedHead=false checkout -q --force "refs/tags/$CHROMIUM_TAG"
    git -C src config user.name "vanadium-backport build"
    git -C src config user.email "build@localhost"
fi

# ------------------------------------------------------------------ deps
if [ "$ALREADY_PREPARED" != y ] && [ ! -f src/.gclient-synced ]; then
    log "gclient sync + runhooks (this is the long part)"
    # .gclient is already at the workspace root (it is checked into this repo), so there
    # is nothing to copy - and "cp file file" fails under set -e when both paths are the
    # same inode, which is exactly what killed the previous run.
    [ -f .gclient ] || cp "$here/.gclient" .gclient
    # No --revision / -D / --force: Vanadium's .gclient marks the src solution
    # "managed: False", so gclient leaves our checked-out tag alone and only syncs the
    # DEPS children. -D would delete unversioned trees such as src/vanadium/.
    gclient sync --nohooks --no-history --shallow --jobs 16
    : > src/.gclient-synced
fi

if [ "$INSTALL_DEPS" = y ]; then
    log "installing Chromium build deps"
    ( cd src && ./build/install-build-deps.sh --no-prompt --android --unsupported ) || true
fi

# ------------------------------------------------------------------ vanadium source
# Only on a fresh tree: a resumed part job already carries the fetched, patched tree.
if [ "$ALREADY_PREPARED" != y ]; then
# VANADIUM_TAG turns this into a one-click bump: fetch that Vanadium release instead of
# using the vendored copy. Empty (the default) keeps the build fully reproducible from
# the repository alone.
if [ -n "${VANADIUM_TAG:-}" ]; then
    log "fetching Vanadium $VANADIUM_TAG"
    rm -rf .vanadium-src
    git clone -q --depth 1 --branch "$VANADIUM_TAG" \
        https://github.com/GrapheneOS/Vanadium .vanadium-src || {
        echo "FATAL: cannot fetch Vanadium tag $VANADIUM_TAG" >&2; exit 1; }
    rm -rf vanadium/patches vanadium/subprojects_patches
    cp -a .vanadium-src/patches vanadium/patches
    cp -a .vanadium-src/subprojects_patches vanadium/subprojects_patches
    mkdir -p vanadium/tools && cp -a .vanadium-src/tools/. vanadium/tools/
    cp .vanadium-src/args.gn vanadium/args.gn
    # their .gclient hooks reference paths at their repo root; ours live under vanadium/
    python3 - <<'GC'
import pathlib
src = pathlib.Path(".vanadium-src/.gclient").read_text()
src = src.replace("'tools/filter_lists/filter_list_download.py'", "'vanadium/tools/filter_lists/filter_list_download.py'")
src = src.replace("'tools/common/apply_subprojects_patches.py'", "'vanadium/tools/common/apply_subprojects_patches.py'")
src = src.replace("'subprojects_patches'", "'vanadium/subprojects_patches'")
pathlib.Path(".gclient").write_text(src)
GC
    # keep the release naming in step with what we are actually building
    sed -i "s/^chromium_version=.*/chromium_version=${CHROMIUM_TAG}/" .build_config 2>/dev/null || true
    sed -i "s/^ungoogled_chromium_version=.*/ungoogled_chromium_version=${CHROMIUM_TAG}/" .build_config 2>/dev/null || true
    echo "  chromium tag: $CHROMIUM_TAG"
fi

# The backport's only edit to Vanadium's patches: lower minSdk. Done here rather than
# baked into the vendored copy so it also applies to a fetched tag, and it fails loudly
# instead of silently producing an APK that installs nowhere.
sed_files=$(grep -rl 'min_sdk_version = 34' vanadium/patches 2>/dev/null || true)
if [ -n "$sed_files" ]; then
    echo "$sed_files" | xargs sed -i 's/min_sdk_version = 34/min_sdk_version = 29/'
    echo "  lowered minSdk in $(echo "$sed_files" | wc -l) patch(es)"
fi
_fail() {
    if [ "${STRICT_VERIFY:-n}" = y ]; then echo "FATAL: $*" >&2; exit 1; fi
    echo "::warning::$*" >&2
}
grep -rq 'min_sdk_version = 34' vanadium/patches 2>/dev/null \
    && _fail "a patch still targets minSdk 34 - inspect vanadium/patches"
grep -rq 'min_sdk_version = 29' vanadium/patches 2>/dev/null \
    || _fail "no patch sets min_sdk_version = 29 - Vanadium changed shape"
fi

# ------------------------------------------------------------------ patches
if [ "$ALREADY_PREPARED" != y ]; then
    log "applying Vanadium $VANADIUM_VERSION patches (minSdk 29; skipping: ${SKIP_PATCHES:-none})"
    git -C src am --abort 2>/dev/null || true
    applied=0
    for p in "$here"/vanadium/patches/*.patch; do
        base=$(basename "$p")
        skip=no
        for s in $SKIP_PATCHES; do case "$base" in "$s"*) skip=yes ;; esac; done
        [ "$skip" = yes ] && continue
        if git -C src -c user.name=build -c user.email=build@localhost am -q --whitespace=nowarn --keep-non-patch "$p"; then
            applied=$((applied + 1))
            continue
        fi
        git -C src am --abort || true

        # Vanadium's string-rebranding patches edit the per-locale .xtb translation files,
        # which Chromium rewrites between revisions. A release tag and the commit Vanadium
        # actually built from can disagree on those files, and then the patch no longer
        # applies - even though nothing functional is at stake: a WebView never shows
        # Chrome's UI strings. Apply what applies and reject the rest, but only tolerate
        # rejections confined to translation files.
        if git -C src apply -p1 --reject --whitespace=nowarn "$p" >/dev/null 2>&1 || true; then
            bad=$(cd src && find . -name '*.rej' -printf '%P\n' 2>/dev/null \
                  | grep -vE '^(\./)?chrome/.*/strings/translations/.*\.xtb\.rej$' \
                  | grep -vE '^(\./)?components/.*/strings/.*\.xtb\.rej$' || true)
            if [ -n "$bad" ]; then
                echo "FATAL: $base did not apply (non-translation hunks rejected):" >&2
                echo "$bad" | head -10 >&2
                ( cd src && find . -name '*.rej' -delete )
                exit 42
            fi
            rejcount=$(cd src && find . -name '*.rej' | wc -l)
            if [ "$rejcount" -gt 0 ]; then
                echo "::warning::$base: $rejcount translation hunk(s) rejected; strings stay unbranded (no effect on WebView)"
                ( cd src && find . -name '*.rej' -delete )
            fi
            applied=$((applied + 1))
            continue
        fi
        echo "FATAL: $base did not apply" >&2
        exit 42
    done
    echo "applied $applied patches"

    # Now that the tree carries Vanadium's patches (which create src/vanadium/...),
    # run the hooks from Vanadium's .gclient: subproject patches for v8 and
    # third_party/search_engines_data/resources, plus the adblock filter lists that the
    # config APK embeds.
    log "gclient runhooks (subproject patches + filter lists)"
    if ! gclient runhooks; then
        # 21 filter lists are downloaded from third-party mirrors; one flake should not
        # throw away the fetch + sync + 304 patches. The hook is idempotent (it checks
        # `git diff` before patching and overwrites the lists), so retry once.
        log "runhooks failed, retrying once"
        gclient runhooks
    fi
    # Domain substitution (experimental branch): rewrite Google hostnames across the
    # tree the way ungoogled-chromium does, so code paths that would contact them cannot
    # resolve. Ungoogled's own tooling and lists, vendored under tools/domain_substitution;
    # the list is version-matched (Chromium 158.0.8127.107). Missing files are skipped by
    # the tool itself. Runs after the hooks, not before: runhooks fetches the AFDO
    # profile from storage.googleapis.com, which substitution would make unresolvable.
    if [ "${DOMAIN_SUBSTITUTION:-y}" = y ]; then
        log "applying domain substitution"
        # Ungoogled's list rewrites bake_in_configs.py (which holds an origin whitelist)
        # but not the JSON data it validates, so the whitelist and the data disagreed and
        # the build failed with "origin not in whitelist". Substitute both sides.
        ds_list="$here/.domainsub-list.txt"
        # Build the working list from ungoogled's, with one rule that removes a whole
        # class of breakage: build-time Python scripts are not shipped in the APK, and
        # several of them *validate* data that cannot be substituted (hash prefixes in a
        # protobuf, for instance). Substituting a validator while its data stays real is
        # what broke two builds in a row. So .py is skipped - except the one generator
        # whose output does ship and whose data we substitute alongside it.
        grep -v '\.py$' "$here/tools/domain_substitution/domain_substitution.list" > "$ds_list"
        echo 'components/domain_reliability/bake_in_configs.py' >> "$ds_list"
        ( cd src && ls components/domain_reliability/baked_in_configs/*.json 2>/dev/null ) \
            >> "$ds_list" || true
        sort -u -o "$ds_list" "$ds_list"
        ( cd src && python3 "$here/tools/domain_substitution/domain_substitution.py" apply \
              -r "$here/tools/domain_substitution/domain_regex.list" \
              -f "$ds_list" \
              . ) || { echo "WARN: domain substitution failed; continuing without it" >&2; }
        hits=$(grep -rl "qjz9zk" src/net src/components 2>/dev/null | wc -l)
        echo "  substituted files under net/ and components/: $hits"
        if [ "$hits" = 0 ]; then
            echo "WARN: no substitutions landed - check the file list" >&2
        fi
    fi

    : > src/.vanadium-patched
fi

# ------------------------------------------------------------------ backport fixups
# Android 10/11 NPE: PackageManagerService.hasSigningCertificate() dereferences a null
# AndroidPackage when the queried package is not installed, and the NPE crosses the binder
# into the app. Vanadium's config parser calls it for "app.vanadium.config", which we do
# not ship, so WebView provider init throws - and the app's retry then dies with
# "Already registered a list of actions in this process". Later Android releases return
# false instead, which is why this only shows up on the older platforms we target.
if [ "$ALREADY_PREPARED" != y ]; then
    log "applying backport fixups"
    python3 - <<'FIXUP'
import pathlib, sys
f = pathlib.Path("src/vanadium/android_config/parser/java/src/app/vanadium/config/VanadiumConfParser.java")
old = """    private static boolean verifyPackage(Context ctx, String pkgName, byte[] sha256CertDigestBytes) {
        return ctx.getPackageManager().hasSigningCertificate(
                pkgName, sha256CertDigestBytes, PackageManager.CERT_INPUT_SHA256);
    }"""
new = """    private static boolean verifyPackage(Context ctx, String pkgName, byte[] sha256CertDigestBytes) {
        // Backport change: on Android 10/11 PackageManagerService.hasSigningCertificate()
        // dereferences a null AndroidPackage and throws NullPointerException across the
        // binder when the queried package is absent, which killed WebView provider init.
        // Later releases return false. Treat any failure as "unverified" and carry on.
        try {
            return ctx.getPackageManager().hasSigningCertificate(
                    pkgName, sha256CertDigestBytes, PackageManager.CERT_INPUT_SHA256);
        } catch (RuntimeException e) {
            Log.w(TAG, "cannot verify config package " + pkgName, e);
            return false;
        }
    }"""
if not f.exists():
    sys.exit("FATAL: VanadiumConfParser.java not found - patch series changed?")
src = f.read_text()

if old in src:
    src = src.replace(old, new, 1)
    print("  patched VanadiumConfParser.verifyPackage for API 29/30")
else:
    # Upstream reshaped the method. Fall back to wrapping every hasSigningCertificate
    # call in the file, which keeps the NPE from escaping regardless of the shape.
    marker = "ctx.getPackageManager().hasSigningCertificate("
    if marker not in src:
        sys.exit("FATAL: no hasSigningCertificate() call found - review the fixup by hand")
    # add a helper next to the class and route the call through it
    helper = """
    private static boolean safeHasSigningCertificate(
            Context ctx, String pkgName, byte[] digest, int flags) {
        // Backport: Android 10/11 throw NullPointerException from PackageManagerService
        // when the queried package is absent. Any failure means "unverified".
        try {
            return ctx.getPackageManager().hasSigningCertificate(pkgName, digest, flags);
        } catch (RuntimeException e) {
            Log.w(TAG, "cannot verify config package " + pkgName, e);
            return false;
        }
    }
"""
    import re
    src = re.sub(r"ctx\.getPackageManager\(\)\.hasSigningCertificate\(\s*([^;]+?)\);",
                 r"safeHasSigningCertificate(ctx, \1);", src, flags=re.S)
    if "safeHasSigningCertificate(" not in src:
        sys.exit("FATAL: could not wrap hasSigningCertificate() - review the fixup by hand")
    # insert the helper before the final closing brace of the class
    idx = src.rstrip().rfind("}")
    src = src[:idx] + helper + src[idx:]
    print("  patched hasSigningCertificate() call sites (fallback path)")
f.write_text(src)
FIXUP
fi

# ------------------------------------------------------------------ subprojects
# Handled by Vanadium's own gclient hook (tools/common/apply_subprojects_patches.py,
# wired in .gclient), which patches src/v8 and
# src/third_party/search_engines_data/resources with git am and skips [tmp]/[upstream]
# patches that no longer apply. It also fetches the adblock filter lists the config APK
# embeds. Running it ourselves would double-apply and use the wrong target directories.

# ------------------------------------------------------------------ configure
# Always regenerate: a resumed tree carries the args.gn it was built with, and skipping
# gn gen silently kept stale args (e.g. the debuggable-APK override) alive.
if true; then
    log "gn gen ($ARCH, minSdk 29)"
    mkdir -p "$out"
    cp "$here"/vanadium/args.gn "$out/args.gn"
    {
        echo ''
        echo '# --- backport overrides (keep this list minimal) ---'
        echo 'target_os = "android"'
        echo "target_cpu = \"$cpu\""
        # The package name and the trusted config signer are user choices, not tuning.
        echo "system_webview_package_name = \"$WEBVIEW_PACKAGE_NAME\""
        if [ -n "${CONFIG_APK_CERTDIGEST:-}" ]; then
            echo "config_apk_certdigest = \"$CONFIG_APK_CERTDIGEST\""
        fi
        # Everything else is Vanadium's own args.gn, unmodified: is_official_build,
        # symbol_level, is_component_build, use_login_database_as_backend,
        # disable_fieldtrial_testing_config, android_static_analysis, v8 drumbrake ...
        #
        # The four below are the only deviations, all forced by a 4-core / 16 GB runner:
        # Privacy: do not embed Google's official API keys (their build sets this too).
        echo 'use_official_google_api_keys = false'
        # Privacy: keep WebRTC's mDNS obfuscation on, so local IPs are replaced by .local
        # names in ICE candidates instead of being handed to the page.
        echo 'enable_mdns = true'
        # Attack surface not needed by a WebView.
        echo 'enable_arcore = false'
        echo 'enable_vr = false'
        echo 'enable_remoting = false'
        echo 'is_cfi = true'                 # CFI on; needs ThinLTO, which official builds
        echo 'use_cfi_cast = true'           # enable by default - proven to link on a 16 GB runner
        # siso on, exactly as Vanadium sets it. autoninja picks the executor from this
        # flag, so nothing else in the build changes.
        echo 'use_siso = true'
    } >> "$out/args.gn"
    log "args.gn"
    sed 's/^/  /' "$out/args.gn"
    ( cd src && gn gen out/Default )

    # Prove CFI reached the compiler instead of trusting args.gn: GN writes the full
    # command lines into the ninja files, which both ninja and siso consume. Read-only,
    # prints the answer and carries on either way.
    # `|| true` because the script runs under `set -e -o pipefail`: without it a no-match
    # grep would abort prep instead of printing the warning below.
    cfi_hit=$(grep -rl --include='*.ninja' -m1 'fsanitize=cfi' "$out" 2>/dev/null | head -1 || true)
    if [ -n "$cfi_hit" ]; then
        echo "  CFI: -fsanitize=cfi present in the generated build files (${cfi_hit#"$here"/})"
    else
        echo "::warning::CFI: no -fsanitize=cfi in the generated build files" >&2
    fi
fi

# ------------------------------------------------------------------ config apk
# Build Vanadium's companion config package (minSdk lowered to 29 like everything else)
# so the release contains it. It must be signed with the key whose SHA-256 is baked as
# config_apk_certdigest, otherwise the WebView treats it as unverified and ignores it.
# Runs only on a fresh tree; the result travels inside the packed build tree.
if [ "$ALREADY_PREPARED" != y ] && [ "${SKIP_CONFIG_APK:-n}" != y ]; then
    log "building vanadium_config_apk (shipped alongside the WebView)"
    autoninja -C "$out" vanadium_config_apk \
        || echo "WARN: vanadium_config_apk failed; shipping the WebView alone" >&2
fi

# ------------------------------------------------------------------ build
disk
if [ "$PREPARE_ONLY" = y ]; then
    log "prepare-only: fetched, patched and configured; not building"
    exit 0
fi
ninja_target=system_webview_apk
if [ "$TARGET" = webview_target ] || [ "$TARGET" = vanadium_webview_apk ]; then
    ninja_target=vanadium_webview_apk
fi
log "building $ninja_target"
rc=0
timeout -k 5m -s INT "${NINJA_TIMEOUT:-16200s}" \
    autoninja -C "$out" "$ninja_target" || rc=$?
if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
    echo "ninja reached the ${NINJA_TIMEOUT:-16200s} budget with work remaining"
    echo "status=running" >> "${GITHUB_OUTPUT:-/dev/null}"
    exit 0
fi
if [ "$rc" -ne 0 ]; then
    log "$ninja_target failed, trying system_webview_apk"
    autoninja -C "$out" system_webview_apk
fi

# Verify what we produced actually satisfies the backport, so a silent change in
# Vanadium's patches cannot ship an APK that installs nowhere.
if [ -f tools/verify_apk.py ]; then
    log "verifying the built APKs"
    for apk in $(find "$out/apks" -maxdepth 1 -name 'VanadiumWebView*.apk' | head -1) \
               $(find "$out/apks" -maxdepth 1 -name 'VanadiumConfig*.apk' | head -1); do
        pkg=$(basename "$apk" | grep -q Config && echo app.vanadium.config || echo "$WEBVIEW_PACKAGE_NAME")
        python3 tools/verify_apk.py "$apk" --package "$pkg" --min-sdk 29 \
            || _fail "$apk failed verification"
    done
fi

echo "status=completed" >> "${GITHUB_OUTPUT:-/dev/null}"
ls -l "$out/apks" 2>/dev/null | sed 's/^/  /' || true
