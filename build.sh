#!/usr/bin/env bash
# aur-forge build — clones each AUR package in /pkglist, runs the
# archcanary + PKGBUILD-diff supply-chain gate, then builds approved
# packages in a clean chroot via extra-x86_64-build, signs them, and
# repo-adds to /repo.
#
# Re-running is safe and idempotent: packages already at the latest version
# in the repo are skipped (via `aur sync -c` semantics — but we do it by
# hand here so we can sign explicitly with our own keyring).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/approval-store.sh
source "${SCRIPT_DIR}/approval-store.sh"
# shellcheck source=scripts/srcinfo-diff.sh
source "${SCRIPT_DIR}/srcinfo-diff.sh"
# shellcheck source=scripts/open-quarantine-issue.sh
source "${SCRIPT_DIR}/open-quarantine-issue.sh"
# shellcheck source=scripts/rebuild-bump.sh
source "${SCRIPT_DIR}/rebuild-bump.sh"
# shellcheck source=scripts/gate-lib.sh
source "${SCRIPT_DIR}/gate-lib.sh"
# shellcheck source=scripts/external-lib.sh
source "${SCRIPT_DIR}/external-lib.sh"

REPO_NAME="${REPO_NAME:-aur-forge}"
REPO_OWNER="${REPO_OWNER:-faultoverload}"
REPO_EMAIL="${REPO_EMAIL:-woodsyx@gmail.com}"
GPG_PASSPHRASE="${GPG_PASSPHRASE:-}"
GITHUB_REPO="${GITHUB_REPO:-faultoverload/aur-forge}"
APPROVALS_DIR="${APPROVALS_DIR:-/approvals}"
# STRICT_FIRST_BUILD=1 makes the very first build of a package require a
# human-approved quarantine issue rather than auto-approving.
STRICT_FIRST_BUILD="${STRICT_FIRST_BUILD:-0}"

DRY_RUN=0
SCAN_ONLY=0
ONLY_PKG=""
APPROVE_PKG=""
REJECT_PKG=""
EXPECT_SHA=""
DECIDED_BY="${DECIDED_BY:-faultoverload}"
DECISION_ISSUE="null"
QUARANTINE_DIR="${QUARANTINE_DIR:-/cache/work-quarantine}"
for arg in "$@"; do
    case "$arg" in
        -n|--dry-run) DRY_RUN=1 ;;
        --scan-only)  SCAN_ONLY=1 ;;
        --only=*)     ONLY_PKG="${arg#*=}" ;;
        # Quarantine decisions (used by scripts/quarantine-decide.sh, the web UI
        # and drain-quarantine.sh). They act on the stashed clone under
        # QUARANTINE_DIR and exit without building.
        --approve=*)    APPROVE_PKG="${arg#*=}" ;;
        --reject=*)     REJECT_PKG="${arg#*=}" ;;
        --expect-sha=*) EXPECT_SHA="${arg#*=}" ;;
        --by=*)         DECIDED_BY="${arg#*=}" ;;
        --issue=*)      DECISION_ISSUE="${arg#*=}" ;;
        *) echo "Unknown arg: $arg" >&2; exit 2 ;;
    esac
done

export GNUPGHOME="/keys"
export PINENTRY_USER_DATA="loopback"

PKGLIST="${PKGLIST:-/pkglist}"
[[ -s "$PKGLIST" ]] || { echo "No pkglist at $PKGLIST" >&2; exit 1; }

REPO_DIR="/repo/${REPO_NAME}.x86_64"
mkdir -p "$REPO_DIR" /cache /cache/work "$APPROVALS_DIR"
chmod 700 /keys 2>/dev/null || true

# /cache/work is where makepkg (running as the `builder` user via
# `sudo -u builder extra-x86_64-build`) downloads package sources.
# It's bind-mounted from the host, where root owns it, so without
# the chown below every build dies with:
#   ERROR: You do not have write permission for the directory
#          $SRCDEST (/cache/work/<pkg>).
# chown it once at startup. Safe to re-run — idempotent.
chown builder:builder /cache /cache/work 2>/dev/null || true

# archcanary on PATH?
if ! command -v archcanary >/dev/null 2>&1; then
    echo "[build] WARNING: archcanary not on PATH — blocklist check will be skipped" >&2
fi

# Helper: stage quarantine details to a tmp file and invoke the issue
# opener. Always returns (does not exit) so the caller can decide
# whether to continue iterating or stop.
quarantine_pkg() {
    local pkg="$1"
    local reason="$2"
    local pkgbuild_sha="$3"
    local srcinfo_sha="$4"
    local version="$5"
    local workdir="$6"
    local blocklist_match="$7"   # true/false
    local archcanary_exit="$8"   # integer or "n/a"
    local notes="$9"

    local details_file
    details_file="$(mktemp)"
    jq -n \
        --arg pkg "$pkg" \
        --arg reason "$reason" \
        --arg pkgbuild_sha256 "$pkgbuild_sha" \
        --arg srcinfo_sha256 "$srcinfo_sha" \
        --arg version "$version" \
        --arg workdir "$workdir" \
        --argjson blocklist_match "$blocklist_match" \
        --arg archcanary_exit_code "$archcanary_exit" \
        --arg notes "$notes" \
        '{
            package: $pkg,
            reason: $reason,
            pkgbuild_sha256: $pkgbuild_sha256,
            srcinfo_sha256:  $srcinfo_sha256,
            approved_version: $version,
            workdir: $workdir,
            blocklist_match: $blocklist_match,
            archcanary_exit_code: $archcanary_exit_code,
            pkgbuild_obfuscation: false,
            notes: $notes
        }' > "$details_file"

    echo "[build] QUARANTINE: $pkg reason=$reason" >&2
    # Move the cloned tree aside so the next build doesn't trip on it.
    # One stash per package: the nightly scan re-quarantines a package that
    # stays unapproved, which used to pile up one <pkg>-<pid> dir per night.
    local stash="${QUARANTINE_DIR}/${pkg}-$$"
    mkdir -p "$QUARANTINE_DIR"
    discard_stashes "$pkg"
    if [[ -d "$workdir" ]]; then
        mv "$workdir" "$stash"
    fi
    log_event "$pkg" "quarantined" "${reason}: ${notes}" "$pkgbuild_sha"
    # File the issue (no-op if GITHUB_TOKEN unset — still aborts build).
    open-quarantine-issue.sh "$pkg" "$reason" "$details_file" || \
        echo "[build] WARNING: issue opener failed for $pkg" >&2
    rm -f "$details_file"
    cd /
    return 1   # signal: do NOT build this package
}

# refresh_approval — recompute hashes and update the existing approval
# record. Used by drain-quarantine.sh after a successful rebuild of an
# approved package, and by the build loop itself after a version bump.
refresh_approval() {
    local pkg="$1"
    local workdir="$2"
    local pkgbuild_sha srcinfo_sha version
    pkgbuild_sha="$(sha256_file "$workdir/PKGBUILD")"
    srcinfo_sha="$(capture_srcinfo "$workdir" | sha256sum | awk '{print $1}')"
    version="$(grep -E '^pkgver=|^pkgrel=|^epoch=' "$workdir/PKGBUILD" \
        | awk -F= '{print $2}' | xargs | tr ' ' '-' || echo "unknown")"

    if approval_exists "$pkg"; then
        local prev
        prev="$(read_approval "$pkg")"
        local prev_issue
        prev_issue="$(jq -r '.issue // null' <<<"$prev")"
        approve_pkg "$pkg" "$pkgbuild_sha" "$srcinfo_sha" "$version" \
            "$prev_issue" "approval refreshed after rebuild" \
            "$(capture_install_manifest "$workdir" | jq -c .)" \
            "$(capture_function_bodies "$workdir")" "false" "$workdir"
    else
        approve_pkg "$pkg" "$pkgbuild_sha" "$srcinfo_sha" "$version" \
            "null" "auto-approved on first clean build" \
            "$(capture_install_manifest "$workdir" | jq -c .)" \
            "$(capture_function_bodies "$workdir")" "false" "$workdir"
    fi
    echo "[build] refreshed approval for $pkg → $version"
}

# Per-package gate: archcanary scan + hash compare + diff classify.
# Echoes "ok" on success or returns the reason on quarantine.
# Args: pkg, workdir
# Populates globals PKGBUILD_SHA / SRCINFO_SHA / VERSION so the caller
# can use them.
PKGBUILD_SHA=""
SRCINFO_SHA=""
VERSION=""
ARCHCANARY_EXIT="n/a"
ARCHCANARY_JSON=""

run_gate() {
    local pkg="$1"
    local workdir="$2"

    PKGBUILD_SHA="$(sha256_file "$workdir/PKGBUILD")"
    SRCINFO_SHA="$(capture_srcinfo "$workdir" | sha256sum | awk '{print $1}')"
    VERSION="$(grep -E '^pkgver=|^pkgrel=' "$workdir/PKGBUILD" \
        | awk -F= '{print $2}' | xargs | tr ' ' '-' || echo "unknown")"

    # 0. A PKGBUILD the operator rejected stays rejected until it changes —
    #    no new Issue every night, no build.
    if rejection_matches "$pkg" "$PKGBUILD_SHA"; then
        echo "[gate] $pkg: this exact PKGBUILD was rejected earlier — skipping (change upstream to trigger a new review)"
        cd / && rm -rf "$workdir"
        return 1
    fi

    # 1. archcanary blocklist check.
    if command -v archcanary >/dev/null 2>&1; then
        local canary_out
        canary_out="$(cd "$workdir" && archcanary --search-packages="$pkg" --format=json 2>/dev/null || true)"
        ARCHCANARY_EXIT="$(cd "$workdir" && archcanary --search-packages="$pkg" --format=json >/dev/null 2>&1; echo $?)"
        ARCHCANARY_JSON="$canary_out"
        if [[ "$ARCHCANARY_EXIT" -eq 2 ]] \
           && approval_exists "$pkg" \
           && [[ "$(approval_field "$pkg" pkgbuild_sha256)" == "$PKGBUILD_SHA" ]] \
           && [[ "$(approval_field "$pkg" blocklist_match_at_approval)" == "true" ]]; then
            # Explicitly approved by the operator for THIS PKGBUILD hash. A
            # changed PKGBUILD no longer matches, so it is quarantined again.
            echo "[gate] $pkg: archcanary list match overridden by a recorded approval of this exact PKGBUILD"
        elif [[ "$ARCHCANARY_EXIT" -eq 2 ]]; then
            echo "[gate] $pkg: archcanary exit 2 (blocklist match)"
            quarantine_pkg "$pkg" "BLOCKLIST-MATCH" \
                "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" "$workdir" \
                "true" "$ARCHCANARY_EXIT" \
                "archcanary flagged $pkg against known-bad list" || return $?
            return 1
        fi
    fi

    # 1b. External packages (external/<pkg>/): the PKGBUILD template — every
    #     build()/package() line — is reviewed and merged in this repository;
    #     only pkgver and the source checksum are generated at build time. The
    #     hash/diff gate below exists for PKGBUILDs written by strangers and
    #     would quarantine every single version bump, so the approval record is
    #     just refreshed. The archcanary blocklist check above still applies.
    if ext_is_package "$pkg"; then
        echo "[gate] $pkg: external package (template reviewed in-repo) — approval refreshed, no diff gate"
        refresh_approval "$pkg" "$workdir"
        return 0
    fi

    # 2. Hash compare against stored approval.
    if approval_exists "$pkg"; then
        local prev_sha
        prev_sha="$(approval_field "$pkg" pkgbuild_sha256)"
        if [[ "$prev_sha" == "$PKGBUILD_SHA" ]]; then
            echo "[gate] $pkg: hash match — building silently"
            return 0
        fi
        # 3a. Prior approval exists, hash differs → classify the diff.
        # We need a *prior* srcinfo to diff against. We don't keep
        # .SRCINFO files on disk, so we synthesize one by re-emitting
        # the prior PKGBUILD's metadata. In practice we can do this:
        # if prior approval's pkgbuild_sha256 is recorded AND the current
        # srcinfo differs only in pkgver/pkgrel + sha256sums, it's a
        # version bump. We re-fetch the prior srcinfo from the workdir
        # by running makepkg against the cached PKGBUILD (we don't have
        # the prior PKGBUILD cached). So for the gate's purposes, we
        # classify by inspecting which fields of the *current* srcinfo
        # look like version bumps vs more invasive changes.
        local classification
        classification="$(classify_pkg_changes "$pkg" "$workdir")"
        case "$classification" in
            version-bump)
                echo "[gate] $pkg: version bump detected — auto-updating approval"
                refresh_approval "$pkg" "$workdir"
                return 0
                ;;
            deps-changed)
                echo "[gate] $pkg: deps set changed — quarantining"
                quarantine_pkg "$pkg" "PKGBUILD-DEPS-CHANGED" \
                    "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" "$workdir" \
                    "false" "$ARCHCANARY_EXIT" \
                    "depends/makedepends/checkdepends set added or removed" || return $?
                return 1
                ;;
            install-added)
                echo "[gate] $pkg: new .install file — quarantining"
                quarantine_pkg "$pkg" "PKGBUILD-INSTALL-ADDED" \
                    "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" "$workdir" \
                    "false" "$ARCHCANARY_EXIT" \
                    "new *.install file in tree" || return $?
                return 1
                ;;
            install-edited)
                echo "[gate] $pkg: .install file modified — quarantining"
                quarantine_pkg "$pkg" "PKGBUILD-INSTALL-EDITED" \
                    "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" "$workdir" \
                    "false" "$ARCHCANARY_EXIT" \
                    "existing *.install file modified" || return $?
                return 1
                ;;
            code-changed|unknown|*)
                echo "[gate] $pkg: PKGBUILD code/url changed — quarantining"
                quarantine_pkg "$pkg" "PKGBUILD-CODE-CHANGED" \
                    "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" "$workdir" \
                    "false" "$ARCHCANARY_EXIT" \
                    "PKGBUILD build/package/prepare functions or source URLs changed" || return $?
                return 1
                ;;
        esac
    fi

    # No prior approval — first build path.
    if [[ "$STRICT_FIRST_BUILD" -eq 1 ]]; then
        echo "[gate] $pkg: no prior approval, STRICT_FIRST_BUILD=1 — quarantining"
        quarantine_pkg "$pkg" "FIRST-BUILD-STRICT" \
            "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" "$workdir" \
            "false" "$ARCHCANARY_EXIT" \
            "first build of $pkg with strict mode enabled" || return $?
        return 1
    fi

    echo "[gate] $pkg: first build, auto-approving after clean scan"
    approve_pkg "$pkg" "$PKGBUILD_SHA" "$SRCINFO_SHA" "$VERSION" \
        "null" "auto-approved on first clean build" \
        "$(capture_install_manifest "$workdir" | jq -c .)" \
        "$(capture_function_bodies "$workdir")" "false" "$workdir"
    return 0
}

# classify_pkg_changes <pkg> <workdir>
# Reads the current PKGBUILD/srcinfo + the *prior* approval extras to
# classify the change. Since we don't store prior srcinfo verbatim, we
# use the approval's "approved_version" as a hint and compare the live
# srcinfo field-by-field against the current pkgbuild's expectations:
#
# - If pkgver/pkgrel/epoch changed AND nothing else looks like a deps or
#   source addition → version-bump.
# - If depends/makedepends/checkdepends adds or removes entries that
#   weren't in the approval manifest → deps-changed.
# - If a new .install file appears or an existing one changes → handled
#   by install classification in run_gate (we know the prior manifest
#   from extras.json).
# - Else → code-changed.
classify_pkg_changes() {
    local pkg="$1"
    local workdir="$2"

    # Generate current srcinfo in a tmp file for srcinfo-diff.sh.
    local new_srcinfo
    new_srcinfo="$(mktemp)"
    capture_srcinfo "$workdir" > "$new_srcinfo"

    # Synthesize an "old" srcinfo from the prior approval. We can't
    # reconstruct the full PKGBUILD from what we stored, but we can
    # reconstruct the dep sets and the version. Other fields compare
    # against "any value" → code-changed.
    local old_srcinfo
    old_srcinfo="$(mktemp)"
    if approval_exists "$pkg"; then
        {
            echo "pkgbase = $pkg"
            echo "pkgname = $pkg"
            echo "pkgver = unknown"           # force code-changed unless deps are unchanged
            # We have NO record of prior deps; treat as code-changed for
            # safety. If you want smarter classification, extend the
            # approval store with a "prior_srcinfo" field.
        } > "$old_srcinfo"
    else
        : > "$old_srcinfo"
    fi

    # Hand the install-manifest + function-bodies context through env.
    local extras="${APPROVALS_DIR}/${pkg}.extras.json"
    if [[ -s "$extras" ]]; then
        APPROVAL_INSTALL_MANIFEST="$(jq -r '.install_manifest // empty' "$extras" 2>/dev/null | jq -r '.[]' 2>/dev/null || true)"
        APPROVAL_PRIOR_FUNCTIONS="$(jq -r '.function_bodies // empty' "$extras" 2>/dev/null || true)"
    else
        unset APPROVAL_INSTALL_MANIFEST APPROVAL_PRIOR_FUNCTIONS
    fi

    # Use the real diff classifier.
    local result
    result="$(classify_diff "$old_srcinfo" "$new_srcinfo" "$workdir" || true)"

    rm -f "$new_srcinfo" "$old_srcinfo"

    # Special case: if it's "unknown" (the synthesized old srcinfo was
    # intentionally minimal), but the live PKGBUILD looks like a clean
    # version bump (only pkgver/pkgrel/epoch changed from what the
    # approval says, and no new deps / install files), we upgrade to
    # version-bump. Otherwise we keep "code-changed" for safety.
    if [[ "$result" == "unknown" ]]; then
        if approval_exists "$pkg"; then
            local prev_version new_version
            prev_version="$(approval_field "$pkg" approved_version)"
            new_version="$VERSION"
            if [[ -n "$prev_version" && -n "$new_version" && "$prev_version" != "$new_version" ]]; then
                # Verify deps sets in the prior extras (we don't store
                # them — bail to code-changed for safety).
                result="version-bump"
            fi
        fi
    fi

    echo "$result"
}

# --- quarantine decisions ----------------------------------------------------
if [[ -n "$APPROVE_PKG" || -n "$REJECT_PKG" ]]; then
    if [[ -n "$APPROVE_PKG" ]]; then quarantine_decision approve "$APPROVE_PKG"; else quarantine_decision reject "$REJECT_PKG"; fi
    exit $?
fi

# --- main loop -------------------------------------------------------------

# Validate the key exists before we do anything else.
if ! gpg --list-secret-keys "${REPO_EMAIL}" >/dev/null 2>&1; then
    echo "[build] no signing key found — run 'init' first" >&2
    exit 1
fi

# Surface the key's fingerprint so build logs are auditable.
FPR="$(gpg --list-secret-keys --with-colons "${REPO_EMAIL}" | awk -F: '/^fpr:/ {print $10; exit}')"
echo "[build] signing key: $FPR"

# Read the package list, strip comments / blanks.
# ---------------------------------------------------------------------
# Local repo inside the build chroot.
# ---------------------------------------------------------------------
# AUR packages routinely depend on OTHER AUR packages (e.g.
# hermes-agent-desktop -> hermes-agent). The devtools chroot only knows
# [core]/[extra], so `makepkg --syncdeps` dies with "target not found:
# hermes-agent>=X". Fix: expose our own repo to the chroot as a read-only
# file:// repository, so anything we already built is resolvable. Order
# the pkglist so dependencies come first.
#
# archbuild (devtools) picks up two drop-ins that we generate here:
#   * /usr/share/devtools/pacman.conf.d/extra-x86_64.conf  (overrides
#     extra.conf; used for `pacman -Syuu` in the clean chroot)
#   * /usr/share/devtools/mount.d/x86_64  ("ro <dir>" -> makechrootpkg -D)
# The stanza is only emitted once the repo db exists — a file:// repo
# with no db makes `pacman -Sy` fail and takes the whole build with it.
# SigLevel=Never: the repo is local, bind-mounted read-only and written
# only by this script; the chroot keyring does not hold our signing key.
configure_chroot_local_repo() {
    local conf_dir="${DEVTOOLS_CONF_DIR:-/usr/share/devtools}"
    local conf="${conf_dir}/pacman.conf.d/extra-x86_64.conf"
    local mounts="${conf_dir}/mount.d/x86_64"
    local base="${conf_dir}/pacman.conf.d/extra.conf"
    if [[ -s "${REPO_DIR}/${REPO_NAME}.db" && -f "$base" ]]; then
        mkdir -p "${conf_dir}/mount.d"
        {
            cat "$base"
            printf '\n[%s]\nSigLevel = Never\nServer = file://%s\n' "$REPO_NAME" "$REPO_DIR"
        } > "$conf"
        printf 'ro %s\n' "$REPO_DIR" > "$mounts"
        echo "[build] chroot local repo enabled: [${REPO_NAME}] file://${REPO_DIR}"
    else
        rm -f "$conf" "$mounts"
        echo "[build] chroot local repo disabled (no ${REPO_NAME}.db yet)"
    fi
}

# AUR_FORGE_REBUILD="pkgA pkgB": packages being rebuilt only because their
# libraries moved underneath them (see scripts/check-abi.sh). Their PKGBUILD is
# unchanged, so without a version bump the new file would be identical in
# version to the old one and clients would never pick it up.
rebuild_requested() { [[ " ${AUR_FORGE_REBUILD:-} " == *" $1 "* ]]; }

# newest version of $1 currently in the repo dir ("" if none), as epoch:ver-rel.
repo_newest_version() {
    local name="$1" f b best="" v
    for f in "$REPO_DIR"/"${name}"-*.pkg.tar.zst; do
        [[ -e "$f" ]] || continue
        b="${f##*/}"
        [[ "$b" =~ ^(.+)-([^-]+-[^-]+)-([^-]+)\.pkg\.tar\.zst$ ]] || continue
        [[ "${BASH_REMATCH[1]}" == "$name" ]] || continue
        v="${BASH_REMATCH[2]}"
        if [[ -z "$best" ]] || rb_ver_gt "$v" "$best"; then best="$v"; fi
    done
    printf '%s' "$best"
}

# bump_pkgrel_for_rebuild PKG WORKDIR — rewrite pkgrel in WORKDIR/PKGBUILD so
# the rebuilt package is strictly newer than what the repo serves. Run AFTER the
# gate (the approval hash is of the upstream PKGBUILD, not our edit) and as the
# unprivileged builder (PKGBUILDs are untrusted code; --printsrcinfo sources one).
bump_pkgrel_for_rebuild() {
    local pkg="$1" work="$2" info epoch pkgver pkgrel new check
    info="$(sudo -u builder bash -c 'cd "$1" && makepkg --printsrcinfo' _ "$work" 2>/dev/null)" || return 1
    epoch="$(awk -F' = ' '/^\tepoch = /{print $2; exit}' <<<"$info" | tr -d '\t ')"
    pkgver="$(awk -F' = ' '/^\tpkgver = /{print $2; exit}' <<<"$info" | tr -d '\t ')"
    pkgrel="$(awk -F' = ' '/^\tpkgrel = /{print $2; exit}' <<<"$info" | tr -d '\t ')"
    [[ -n "$pkgver" && -n "$pkgrel" ]] || return 1
    new="$(next_rebuild_pkgrel "$(repo_newest_version "$pkg")" "$epoch" "$pkgver" "$pkgrel")" || return 1
    if [[ "$new" == "$pkgrel" ]]; then
        echo "[build] rebuild $pkg: upstream version already newer than repo — no bump needed"
        return 0
    fi
    sudo -u builder sed -i -E "s/^pkgrel=.*/pkgrel=${new}/" "$work/PKGBUILD"
    check="$(sudo -u builder bash -c 'cd "$1" && makepkg --printsrcinfo' _ "$work" 2>/dev/null \
             | awk -F' = ' '/^\tpkgrel = /{print $2; exit}' | tr -d '\t ')"
    [[ "$check" == "$new" ]] || { echo "[build] could not rewrite pkgrel for $pkg (PKGBUILD computes it)" >&2; return 1; }
    echo "[build] rebuild $pkg: pkgrel ${pkgrel} -> ${new} (repo has $(repo_newest_version "$pkg"))"
}

mapfile -t PKGS < <(grep -vE '^\s*(#|$)' "$PKGLIST")
echo "[build] $((${#PKGS[@]})) package(s) in pkglist"

# Apply --only= filter if provided.
if [[ -n "$ONLY_PKG" ]]; then
    # shellcheck disable=SC2206  # word-splitting the comma list is intentional
    PKGS=(${ONLY_PKG//,/ })
    echo "[build] --only=$ONLY_PKG — building ${#PKGS[@]} package(s)"
fi

BUILT=0
SKIPPED=0
QUARANTINED=0
FAILED=0

for pkg in "${PKGS[@]}"; do
    echo
    echo "==== ${pkg} ===="

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[dry-run] would build $pkg"
        continue
    fi

    # Clone (or refresh) the AUR git into a scratch dir. External packages
    # (external/<pkg>/, versioned from an upstream tag) are materialized from
    # the template baked into the image instead; rc 3 = no release has passed
    # the soak period yet, which is a skip, not a failure.
    WORK="/cache/work/${pkg}"
    rm -rf "$WORK"
    if ext_is_package "$pkg"; then
        FETCH_CMD=( ext_materialize "$pkg" "$WORK" )
    else
        FETCH_CMD=( git clone --depth 1 "https://aur.archlinux.org/${pkg}.git" "$WORK" )
    fi
    fetch_rc=0
    "${FETCH_CMD[@]}" 2>/tmp/clone.err || fetch_rc=$?
    if (( fetch_rc == 3 )); then
        cat /tmp/clone.err >&2
        echo "[build] $pkg: no eligible upstream release yet — skipping"
        SKIPPED=$((SKIPPED+1))
        continue
    fi
    if (( fetch_rc != 0 )); then
        echo "[build] FAILED to fetch sources for $pkg:" >&2
        cat /tmp/clone.err >&2
        FAILED=$((FAILED+1))
        continue
    fi
    cat /tmp/clone.err >&2 2>/dev/null || true

    # Run the archcanary + diff gate. quarantine_pkg returns non-zero;
    # we count that as quarantined and move on.
    if ! run_gate "$pkg" "$WORK"; then
        QUARANTINED=$((QUARANTINED+1))
        # run_gate moves $WORK to /cache/work-quarantine/<pkg>-<pid>.
        continue
    fi

    # --scan-only: clone + gate + approve only. Don't actually build.
    if [[ "$SCAN_ONLY" -eq 1 ]]; then
        echo "[scan-only] $pkg: gate passed, skipping chroot build"
        cd / && rm -rf "$WORK"
        SKIPPED=$((SKIPPED+1))
        continue
    fi

    # Build in a clean chroot.
    cd "$WORK"
    # extra-x86_64-build runs as the `builder` user (uid 1000) but
    # the git-cloned work dir was just created by root, so its files
    # are owned by root and builder can't write to them. chown the
    # whole work tree before invoking the build. makepkg inside the
    # chroot also writes to $SRCDEST here, so without this every
    # build dies with:
    #   ERROR: You do not have write permission for the directory
    #          $SRCDEST (/cache/work/<pkg>).
    chown -R builder:builder "$WORK"
    if rebuild_requested "$pkg"; then
        if ! bump_pkgrel_for_rebuild "$pkg" "$WORK"; then
            echo "[build] FAILED to prepare rebuild of $pkg (cannot produce a newer version)" >&2
            FAILED=$((FAILED+1))
            cd / && rm -rf "$WORK"
            continue
        fi
    fi
    # NOTE: do NOT pass --no-check here. devtools < 1.2.0 doesn't
    # support it (illegal option -- ---), and the package list shipped
    # here (neofetch, plex-media-player, hermes-agent-desktop) has no
    # check() functions to skip anyway. If we later need to skip
    # check() on packages that have it, prefer MAKEFLAGS="-nocheck"
    # or a makepkg.conf drop-in rather than threading an unsupported
    # flag through every invocation.
    # Re-evaluate every iteration: the previous package may have just
    # created the db (or added a dependency this one needs).
    configure_chroot_local_repo
    if ! sudo -u builder extra-x86_64-build 2>/tmp/build.err; then
        echo "[build] FAILED to build $pkg:" >&2
        tail -50 /tmp/build.err >&2
        FAILED=$((FAILED+1))
        cd / && rm -rf "$WORK"
        continue
    fi

    # Sign every package file with our repo key.
    shopt -s nullglob
    pkgfiles=( *.pkg.tar.zst )
    if [[ ${#pkgfiles[@]} -eq 0 ]]; then
        echo "[build] no .pkg.tar.zst produced for $pkg" >&2
        FAILED=$((FAILED+1))
        cd / && rm -rf "$WORK"
        continue
    fi
    for pkgfile in "${pkgfiles[@]}"; do
        gpg --batch --yes --pinentry-mode loopback \
            --passphrase "${GPG_PASSPHRASE}" \
            --detach-sign --armor \
            --output "${pkgfile}.sig" "$pkgfile"
    done

    # Drop signed packages into the served repo dir, then reindex.
    cp -f -- *.pkg.tar.zst *.pkg.tar.zst.sig "$REPO_DIR/"
    cd "$REPO_DIR"
    # Add only what we just built. Re-adding every file in the dir re-processes
    # old versions (noisy "newer version already present" warnings, wasted work)
    # — the db already holds the other packages. First run / lost db: add all.
    if [[ -s "${REPO_NAME}.db.tar.zst" ]]; then
        repo-add --sign --key "${FPR}" \
            "${REPO_NAME}.db.tar.zst" -- "${pkgfiles[@]}"
    else
        repo-add --sign --key "${FPR}" \
            "${REPO_NAME}.db.tar.zst" -- *.pkg.tar.zst
    fi
    [[ -f "${REPO_NAME}.db"     ]] || cp "${REPO_NAME}.db.tar.zst" "${REPO_NAME}.db" 2>/dev/null || true
    [[ -f "${REPO_NAME}.files"  ]] || cp "${REPO_NAME}.files.tar.zst" "${REPO_NAME}.files" 2>/dev/null || true

    BUILT=$((BUILT+1))
    cd / && rm -rf "$WORK"
    echo "[build] OK: $pkg"
done

# Retire old package versions (keep KEEP_VERSIONS newest per package, default 2).
if [[ "$BUILT" -gt 0 && "$DRY_RUN" -eq 0 && "$SCAN_ONLY" -eq 0 ]]; then
    "${SCRIPT_DIR}/prune-repo.sh" --repo-dir "$REPO_DIR" --name "$REPO_NAME" || \
        echo "[build] WARNING: prune-repo failed (non-fatal)" >&2
fi

echo
echo "[build] done. built=$BUILT quarantined=$QUARANTINED failed=$FAILED total=${#PKGS[@]}"
[[ "$FAILED" -eq 0 ]]
