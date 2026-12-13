#!/usr/bin/env bash
# aur-forge external-lib.sh — packages whose PKGBUILD lives in THIS repository
# (external/<pkg>/) instead of the AUR, versioned from an upstream release tag.
#
# Use it for software that is missing from the AUR, or whose AUR / official
# package lags upstream. See external/README.md for how to add one.
#
# An external package is a directory:
#
#   external/<pkg>/PKGBUILD     template; pkgver is a placeholder, sha256sums a
#                               single-line placeholder. Reviewed in git.
#   external/<pkg>/source.conf  KEY=value lines (NOT sourced, parsed):
#       UPSTREAM_TAGS_API  Gitea/GitHub-style "list tags" JSON endpoint. Each
#                          element needs .name and .commit.created
#       TAG_REGEX          ERE a tag must match (default: stable x.y.z tags)
#       SOAK_DAYS          a tag must be at least this old before it is built
#       SOURCE_URL         tarball URL; @TAG@ and @PKGVER@ are substituted
#       UPSTREAM_URL       (optional) project page, shown in the web UI
#
# Public functions (all quiet on stdout except where noted):
#   ext_is_package PKG                 0 if PKG is an external package
#   ext_latest PKG                     prints "<tag><TAB><pkgver>" of the newest
#                                      eligible release; rc 3 = none eligible
#   ext_version PKG                    prints "<pkgver>-<pkgrel>" (same rc)
#   ext_materialize PKG WORKDIR        writes a buildable tree into WORKDIR
#
# Nothing here executes content from source.conf or from the upstream API:
# every value that reaches a PKGBUILD or a URL is validated first.

EXTERNAL_DIR="${EXTERNAL_DIR:-/usr/share/aur-forge/external}"
EXTERNAL_USER_AGENT="${EXTERNAL_USER_AGENT:-aur-forge/1.0 (https://github.com/faultoverload/aur-forge)}"
EXTERNAL_TAG_REGEX_DEFAULT='^v[0-9]+\.[0-9]+\.[0-9]+$'
EXTERNAL_SOAK_DAYS_DEFAULT=3

_ext_log() { printf '[external] %s\n' "$*" >&2; }

# ext_conf_get FILE KEY — value of KEY=... (optionally single/double quoted).
# Parsed with sed, never sourced.
ext_conf_get() {
    local file="$1" key="$2" line
    [[ -f "$file" ]] || return 1
    line="$(grep -E "^${key}=" "$file" | tail -n1)" || return 1
    line="${line#*=}"
    if [[ "$line" =~ ^\'(.*)\'$ || "$line" =~ ^\"(.*)\"$ ]]; then
        line="${BASH_REMATCH[1]}"
    fi
    printf '%s' "$line"
}

# ext_is_package PKG
ext_is_package() {
    local pkg="${1:-}"
    [[ "$pkg" =~ ^[a-z0-9][a-z0-9._+-]{0,63}$ ]] || return 1
    [[ -f "${EXTERNAL_DIR}/${pkg}/PKGBUILD" && -f "${EXTERNAL_DIR}/${pkg}/source.conf" ]]
}

# _ext_ver_gt A B — A is a strictly newer dotted version than B.
_ext_ver_gt() {
    if command -v vercmp >/dev/null 2>&1; then
        (( $(vercmp "$1" "$2") > 0 ))
    else
        [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
    fi
}

# _ext_epoch TIMESTAMP — unix time of an RFC3339 timestamp (offsets allowed).
_ext_epoch() { date -u -d "$1" +%s 2>/dev/null; }

# ext_latest PKG -> "<tag>\t<pkgver>" for the newest tag that matches
# TAG_REGEX, is at least SOAK_DAYS old and has a plain numeric version.
# rc 1 = lookup failed, rc 3 = nothing eligible (yet).
ext_latest() {
    local pkg="$1"
    ext_is_package "$pkg" || { _ext_log "$pkg: not an external package"; return 1; }
    local conf="${EXTERNAL_DIR}/${pkg}/source.conf"
    local api regex soak now json
    api="$(ext_conf_get "$conf" UPSTREAM_TAGS_API)" || { _ext_log "$pkg: UPSTREAM_TAGS_API missing"; return 1; }
    regex="$(ext_conf_get "$conf" TAG_REGEX)" || regex="$EXTERNAL_TAG_REGEX_DEFAULT"
    soak="$(ext_conf_get "$conf" SOAK_DAYS)" || soak="$EXTERNAL_SOAK_DAYS_DEFAULT"
    [[ "$soak" =~ ^[0-9]+$ ]] || { _ext_log "$pkg: SOAK_DAYS must be a whole number, got '$soak'"; return 1; }
    now="${EXTERNAL_NOW:-$(date -u +%s)}"

    json="$(curl -fsS -A "$EXTERNAL_USER_AGENT" --max-time 30 "$api" 2>/dev/null)" || {
        _ext_log "$pkg: tag lookup failed ($api)"; return 1; }

    local best_tag="" best_ver="" name created ver ts
    while IFS=$'\t' read -r name created; do
        [[ -n "$name" && -n "$created" ]] || continue
        [[ "$name" =~ $regex ]] || continue
        ver="${name#v}"
        [[ "$ver" =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue          # no hyphens, no letters: safe pkgver
        ts="$(_ext_epoch "$created")" || continue
        (( now - ts >= soak * 86400 )) || continue                # still soaking
        if [[ -z "$best_ver" ]] || _ext_ver_gt "$ver" "$best_ver"; then
            best_tag="$name"; best_ver="$ver"
        fi
    done < <(jq -r '.[]? | [.name, (.commit.created // empty)] | @tsv' <<<"$json" 2>/dev/null)

    [[ -n "$best_ver" ]] || return 3
    printf '%s\t%s\n' "$best_tag" "$best_ver"
}

# _ext_template_pkgrel PKG — pkgrel from the committed PKGBUILD template.
_ext_template_pkgrel() {
    local rel
    rel="$(sed -n -E 's/^pkgrel=([0-9][0-9.]*)[[:space:]]*(#.*)?$/\1/p' "${EXTERNAL_DIR}/$1/PKGBUILD" | head -n1)"
    [[ -n "$rel" ]] || return 1
    printf '%s' "$rel"
}

# ext_version PKG -> "<pkgver>-<pkgrel>"
ext_version() {
    local pkg="$1" out rc=0 ver rel
    out="$(ext_latest "$pkg")" || rc=$?
    (( rc == 0 )) || return "$rc"
    ver="${out#*$'\t'}"
    rel="$(_ext_template_pkgrel "$pkg")" || { _ext_log "$pkg: no pkgrel= in template"; return 1; }
    printf '%s-%s\n' "$ver" "$rel"
}

# ext_materialize PKG WORKDIR — copy the template, stamp pkgver/pkgrel and the
# tarball's sha256. rc 3 = no eligible release.
ext_materialize() {
    local pkg="$1" work="$2" out rc=0 tag ver url sha tmp
    out="$(ext_latest "$pkg")" || rc=$?
    (( rc == 0 )) || { (( rc == 3 )) && _ext_log "$pkg: no release older than the soak period yet"; return "$rc"; }
    tag="${out%%$'\t'*}"; ver="${out#*$'\t'}"

    local conf="${EXTERNAL_DIR}/${pkg}/source.conf"
    url="$(ext_conf_get "$conf" SOURCE_URL)" || { _ext_log "$pkg: SOURCE_URL missing"; return 1; }
    url="${url//@TAG@/$tag}"; url="${url//@PKGVER@/$ver}"
    [[ "$url" =~ ^https://[A-Za-z0-9._~:/?#@!\&+,=%-]+$ \
       || ( "${EXTERNAL_ALLOW_FILE_URLS:-0}" == "1" && "$url" =~ ^file:///[A-Za-z0-9._~/@+-]+$ ) ]] \
        || { _ext_log "$pkg: refusing source URL '$url'"; return 1; }

    rm -rf "$work"; mkdir -p "$work" || return 1
    cp -a "${EXTERNAL_DIR}/${pkg}/." "$work/" || return 1
    rm -f "$work/source.conf"

    tmp="$(mktemp)"
    if ! curl -fsSL -A "$EXTERNAL_USER_AGENT" --max-time 180 "$url" -o "$tmp"; then
        rm -f "$tmp"; _ext_log "$pkg: could not download $url"; return 1
    fi
    if [[ "$(stat -c %s "$tmp")" -lt 1024 ]]; then
        rm -f "$tmp"; _ext_log "$pkg: $url is suspiciously small — refusing"; return 1
    fi
    sha="$(sha256sum "$tmp" | awk '{print $1}')"; rm -f "$tmp"
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || return 1

    local pb="$work/PKGBUILD"
    if [[ "$(grep -cE '^pkgver=' "$pb")" -ne 1 || "$(grep -cE '^sha256sums=' "$pb")" -ne 1 ]]; then
        _ext_log "$pkg: template must contain exactly one pkgver= and one single-line sha256sums= (see external/README.md)"
        return 1
    fi
    sed -i -E "s/^pkgver=.*/pkgver=${ver}/; s/^sha256sums=.*/sha256sums=('${sha}')/" "$pb" || return 1
    _ext_log "$pkg: building upstream ${tag} (pkgver ${ver}, sha256 ${sha:0:12}…)"
}
