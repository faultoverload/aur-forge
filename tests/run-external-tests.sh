#!/usr/bin/env bash
# aur-forge tests for external packages (scripts/external-lib.sh, external/*).
# Run from the repo root:  bash tests/run-external-tests.sh
# Hermetic: no network. Fake "upstream" JSON/tarballs are file:// URLs.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="${REPO_ROOT}/scripts"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

PASS=0; FAIL=0; FAILED_TESTS=()
pass() { PASS=$((PASS+1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); echo "  FAIL: $1" >&2; }
assert_eq() {
    if [[ "$1" == "$2" ]]; then pass "$3 (got '$1')"; else fail "$3 (expected '$2', got '$1')"; fi
}
rc_of() { local rc=0; "$@" >/dev/null 2>&1 || rc=$?; echo "$rc"; }

# ---------------------------------------------------------------------------
echo "=== fixture: fake upstream ==="
export EXTERNAL_DIR="${TEST_TMP}/external"
export EXTERNAL_ALLOW_FILE_URLS=1
export EXTERNAL_NOW=1800000000           # fixed "now" so soak math is deterministic
day=86400
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S+00:00; }
mkdir -p "${EXTERNAL_DIR}/fakepkg" "${TEST_TMP}/up"

# name -> age in days. Includes: old stable, ancient, young (still soaking),
# a pre-release, a junk tag, and 0.10.0 to catch lexical-vs-numeric ordering.
tags_json() {
    jq -n --argjson now "$EXTERNAL_NOW" --argjson day "$day" '
      def t($n; $age): {name: $n, commit: {created: (($now - $age * $day) | todate | sub("Z$"; "+00:00"))}};
      [ t("v0.1.3"; 40), t("v0.1.7"; 10), t("v0.9.0"; 8), t("v0.10.0"; 5),
        t("v0.11.0"; 1),                      # younger than the soak window
        t("v1.0.0-rc.1"; 20),                 # pre-release: never eligible
        t("nightly"; 20),                     # not a version tag
        {name: "v0.12.0", commit: {}} ]'      # no date: cannot be soaked, skipped
}
tags_json > "${TEST_TMP}/up/tags.json"
for v in v0.1.3 v0.1.7 v0.9.0 v0.10.0 v0.11.0; do
    head -c 4096 /dev/urandom > "${TEST_TMP}/up/${v}.tar.gz"
done

cat > "${EXTERNAL_DIR}/fakepkg/PKGBUILD" <<'EOF'
pkgname=fakepkg
pkgver=0.0.0
pkgrel=2
arch=('x86_64')
source=("$pkgname-$pkgver.tar.gz::https://example.invalid/archive/v$pkgver.tar.gz")
sha256sums=('SKIP')
package() { :; }
EOF
write_conf() {   # write_conf SOAK_DAYS [TAGS_API]
    cat > "${EXTERNAL_DIR}/fakepkg/source.conf" <<EOF
# comment line
UPSTREAM_URL=https://example.invalid/fakepkg
UPSTREAM_TAGS_API=${2:-file://${TEST_TMP}/up/tags.json}
TAG_REGEX=^v[0-9]+\.[0-9]+\.[0-9]+\$
SOAK_DAYS=$1
SOURCE_URL=file://${TEST_TMP}/up/@TAG@.tar.gz
EOF
}
write_conf 3

# shellcheck source=scripts/external-lib.sh
source "${SCRIPTS}/external-lib.sh"

# ---------------------------------------------------------------------------
echo "=== ext_conf_get / ext_is_package ==="
assert_eq "$(ext_conf_get "${EXTERNAL_DIR}/fakepkg/source.conf" SOAK_DAYS)" "3" "reads a plain value"
assert_eq "$(ext_conf_get "${EXTERNAL_DIR}/fakepkg/source.conf" TAG_REGEX)" '^v[0-9]+\.[0-9]+\.[0-9]+$' "reads a regex value verbatim"
assert_eq "$(rc_of ext_conf_get "${EXTERNAL_DIR}/fakepkg/source.conf" NOPE)" "1" "missing key -> rc 1"
assert_eq "$(rc_of ext_is_package fakepkg)" "0" "directory with PKGBUILD + source.conf is external"
assert_eq "$(rc_of ext_is_package neofetch)" "1" "AUR package is not external"
assert_eq "$(rc_of ext_is_package '../etc')" "1" "path-traversal name rejected"
assert_eq "$(rc_of ext_is_package '')" "1" "empty name rejected"

# ---------------------------------------------------------------------------
echo "=== ext_latest: soak, pre-releases, ordering ==="
assert_eq "$(ext_latest fakepkg)" $'v0.10.0\t0.10.0' "soak 3d: newest eligible is 0.10.0 (numeric, not lexical, order; 0.11.0 still soaking)"
write_conf 0
assert_eq "$(ext_latest fakepkg)" $'v0.11.0\t0.11.0' "soak 0 disables the delay (undated v0.12.0 and rc/junk tags still skipped)"
write_conf 6
assert_eq "$(ext_latest fakepkg)" $'v0.9.0\t0.9.0' "soak 6d: 0.10.0 (5d old) not yet eligible"
write_conf 365
assert_eq "$(rc_of ext_latest fakepkg)" "3" "nothing old enough -> rc 3 (a skip, not a failure)"
write_conf 3 "file://${TEST_TMP}/up/does-not-exist.json"
assert_eq "$(rc_of ext_latest fakepkg)" "1" "unreachable API -> rc 1"
echo 'not json' > "${TEST_TMP}/up/bad.json"
write_conf 3 "file://${TEST_TMP}/up/bad.json"
assert_eq "$(rc_of ext_latest fakepkg)" "3" "garbage API body yields nothing eligible, never a bogus version"
write_conf abc
assert_eq "$(rc_of ext_latest fakepkg)" "1" "non-numeric SOAK_DAYS rejected"
write_conf 3

# A tag name smuggling shell/sed/URL metacharacters must never become a version.
jq -n --argjson now "$EXTERNAL_NOW" '[
  {name:"v9.9.9;rm -rf /", commit:{created:"2020-01-01T00:00:00+00:00"}},
  {name:"v9.9.9/../../x",  commit:{created:"2020-01-01T00:00:00+00:00"}},
  {name:"v0.1.7",          commit:{created:"2020-01-01T00:00:00+00:00"}}]' > "${TEST_TMP}/up/evil.json"
write_conf 3 "file://${TEST_TMP}/up/evil.json"
assert_eq "$(ext_latest fakepkg)" $'v0.1.7\t0.1.7' "hostile tag names are ignored"
write_conf 3

echo "=== ext_version ==="
assert_eq "$(ext_version fakepkg)" "0.10.0-2" "version = upstream pkgver + the template's pkgrel"

# ---------------------------------------------------------------------------
echo "=== ext_materialize ==="
W="${TEST_TMP}/work/fakepkg"
ext_materialize fakepkg "$W" 2>/dev/null
assert_eq "$(grep -E '^pkgver=' "$W/PKGBUILD")" "pkgver=0.10.0" "pkgver stamped from the tag"
assert_eq "$(grep -E '^pkgrel=' "$W/PKGBUILD")" "pkgrel=2" "pkgrel left to the template"
want="$(sha256sum "${TEST_TMP}/up/v0.10.0.tar.gz" | awk '{print $1}')"
assert_eq "$(grep -E '^sha256sums=' "$W/PKGBUILD")" "sha256sums=('${want}')" "sha256 of the tag's tarball stamped in"
[[ ! -e "$W/source.conf" ]] && pass "source.conf is not copied into the build tree" || fail "source.conf leaked into build tree"
assert_eq "$(grep -c 'package()' "$W/PKGBUILD")" "1" "the rest of the template is untouched"
diff <(grep -vE '^(pkgver|sha256sums)=' "${EXTERNAL_DIR}/fakepkg/PKGBUILD") <(grep -vE '^(pkgver|sha256sums)=' "$W/PKGBUILD") >/dev/null \
    && pass "only pkgver and sha256sums differ from the committed template" || fail "materialize changed more than pkgver/sha256sums"

write_conf 365
assert_eq "$(rc_of ext_materialize fakepkg "${TEST_TMP}/work/none")" "3" "no eligible release -> rc 3, nothing built"
write_conf 3

head -c 100 /dev/urandom > "${TEST_TMP}/up/v0.10.0.tar.gz"
assert_eq "$(rc_of ext_materialize fakepkg "${TEST_TMP}/work/small")" "1" "a suspiciously small download is refused"
head -c 4096 /dev/urandom > "${TEST_TMP}/up/v0.10.0.tar.gz"

sed -i "s#^SOURCE_URL=.*#SOURCE_URL=http://insecure.invalid/@TAG@.tar.gz#" "${EXTERNAL_DIR}/fakepkg/source.conf"
assert_eq "$(rc_of ext_materialize fakepkg "${TEST_TMP}/work/http")" "1" "plain http:// source URL refused"
write_conf 3
rc="$(EXTERNAL_ALLOW_FILE_URLS=0; rc_of ext_materialize fakepkg "${TEST_TMP}/work/file")"
assert_eq "$rc" "1" "file:// source URL refused unless the test switch is on"

cp "${EXTERNAL_DIR}/fakepkg/PKGBUILD" "${TEST_TMP}/PKGBUILD.good"
printf 'sha256sums=("a")\n' >> "${EXTERNAL_DIR}/fakepkg/PKGBUILD"
assert_eq "$(rc_of ext_materialize fakepkg "${TEST_TMP}/work/dup")" "1" "template with two sha256sums= lines refused (ambiguous stamping)"
cp "${TEST_TMP}/PKGBUILD.good" "${EXTERNAL_DIR}/fakepkg/PKGBUILD"

# ---------------------------------------------------------------------------
echo "=== query_aur_versions integration (lib-aur.sh) ==="
# External names must be answered locally, with no AUR traffic at all.
out="$( export AUR_BASE='https://aur.invalid/never-called?'
        # shellcheck source=scripts/lib-aur.sh
        source "${SCRIPTS}/lib-aur.sh"; query_aur_versions fakepkg )"
assert_eq "$out" $'fakepkg\t0.10.0-2\tnull' "external package reported as <ver>, not out-of-date"
out="$( export AUR_BASE='http://127.0.0.1:9/never?'      # refused instantly: AUR "unreachable"
        source "${SCRIPTS}/lib-aur.sh"; query_aur_versions fakepkg neofetch 2>/dev/null )"
assert_eq "$(wc -l <<<"$out" | tr -d ' ')" "1" "mixed list: external answered locally, AUR names go to the RPC (unreachable here -> no line)"

# ---------------------------------------------------------------------------
echo "=== the real bootvine template ==="
unset EXTERNAL_DIR EXTERNAL_NOW EXTERNAL_ALLOW_FILE_URLS
REAL="${REPO_ROOT}/external/bootvine"
[[ -f "$REAL/PKGBUILD" && -f "$REAL/source.conf" ]] && pass "external/bootvine has PKGBUILD + source.conf" || fail "external/bootvine incomplete"
bash -n "$REAL/PKGBUILD" && pass "PKGBUILD parses" || fail "PKGBUILD has a syntax error"
assert_eq "$(grep -cE '^pkgver=' "$REAL/PKGBUILD")" "1" "exactly one pkgver= line"
assert_eq "$(grep -cE '^sha256sums=' "$REAL/PKGBUILD")" "1" "exactly one single-line sha256sums="
for key in UPSTREAM_TAGS_API TAG_REGEX SOAK_DAYS SOURCE_URL UPSTREAM_URL; do
    [[ -n "$(ext_conf_get "$REAL/source.conf" "$key")" ]] && pass "source.conf sets $key" || fail "source.conf missing $key"
done
re="$(ext_conf_get "$REAL/source.conf" TAG_REGEX)"
for ok in v0.1.7 v0.4.0 v10.20.30; do [[ "$ok" =~ $re ]] && pass "TAG_REGEX accepts $ok" || fail "TAG_REGEX rejects $ok"; done
for bad in v0.4.0-rc.1 0.4.0 v0.4 vlatest v0.4.0.1; do [[ "$bad" =~ $re ]] && fail "TAG_REGEX accepts $bad" || pass "TAG_REGEX rejects $bad"; done
[[ "$(ext_conf_get "$REAL/source.conf" SOAK_DAYS)" =~ ^[1-9][0-9]*$ ]] && pass "bootvine keeps a non-zero soak period (boot-path package)" || fail "bootvine SOAK_DAYS must stay > 0"

# The PKGBUILD's own source URL and the URL we hash must be the same file.
pb_url="$( pkgver=1.2.3; pkgname=bootvine; url=x
           # shellcheck disable=SC1090
           eval "$(sed -n -E 's/^(url)=(.*)$/\1=\2/p' "$REAL/PKGBUILD")"
           eval "$(grep -E '^source=' "$REAL/PKGBUILD")"
           printf '%s' "${source[0]#*::}" )"
conf_url="$(ext_conf_get "$REAL/source.conf" SOURCE_URL)"; conf_url="${conf_url//@TAG@/v1.2.3}"
assert_eq "$pb_url" "$conf_url" "PKGBUILD source URL == the URL aur-forge checksums (tag v1.2.3)"

# package() must produce the dracut module, config and rebuild hook; check statically.
for needle in '--initrd dracut' '--no-enable' '95-bootvine-initramfs.hook' 'rebuild-initramfs' 'dracut-rebuild' 'When = PostTransaction' 'Target = bootvine'; do
    grep -qF -- "$needle" "$REAL/PKGBUILD" && pass "PKGBUILD contains: $needle" || fail "PKGBUILD missing: $needle"
done
# The embedded hook/helper heredocs must be valid scripts.
sed -n "/rebuild-initramfs\" <<'EOF'/,/^EOF/p" "$REAL/PKGBUILD" | sed '1d;$d' > "${TEST_TMP}/helper.sh"
sh -n "${TEST_TMP}/helper.sh" && pass "rebuild-initramfs helper is valid sh" || fail "rebuild-initramfs helper has a syntax error"
mkdir -p "${TEST_TMP}/empty"
out="$(PATH="${TEST_TMP}/empty" /bin/sh "${TEST_TMP}/helper.sh" 2>&1 || true)"
case "$out" in *"rebuild your initramfs"*) pass "helper only prints advice when dracut-rebuild is absent" ;; *) fail "helper should print advice without dracut-rebuild: $out" ;; esac
mkdir -p "${TEST_TMP}/bin"; printf '#!/bin/sh\necho RAN-dracut-rebuild\n' > "${TEST_TMP}/bin/dracut-rebuild"; chmod +x "${TEST_TMP}/bin/dracut-rebuild"
out="$(PATH="${TEST_TMP}/bin:$PATH" sh "${TEST_TMP}/helper.sh" 2>&1)"
case "$out" in *RAN-dracut-rebuild*) pass "helper runs dracut-rebuild when present" ;; *) fail "helper did not run dracut-rebuild: $out" ;; esac

# ---------------------------------------------------------------------------
echo "=== wiring ==="
grep -q 'external-lib.sh' "${REPO_ROOT}/build.sh" && pass "build.sh sources external-lib.sh" || fail "build.sh does not source external-lib.sh"
grep -q 'external-lib.sh' "${REPO_ROOT}/Dockerfile" && pass "Dockerfile symlinks external-lib.sh into /usr/local/bin" || fail "Dockerfile missing external-lib.sh symlink (build.sh would not find it)"
grep -q 'COPY external/' "${REPO_ROOT}/Dockerfile" && pass "Dockerfile bakes external/ into the image" || fail "Dockerfile does not COPY external/"
grep -q 'ext_materialize' "${REPO_ROOT}/build.sh" && pass "build.sh materializes external packages" || fail "build.sh never calls ext_materialize"
grep -qE 'if ext_is_package "\$pkg"; then' "${REPO_ROOT}/build.sh" && pass "build.sh branches on external packages in the gate and fetch" || fail "build.sh has no external branch"
grep -q 'no eligible upstream release yet' "${REPO_ROOT}/build.sh" && pass "build.sh treats rc 3 as a skip" || fail "build.sh would count 'no eligible release' as a failure"

echo
echo "=== summary ==="
echo "passed: $PASS"
echo "failed: $FAIL"
if [[ "$FAIL" -gt 0 ]]; then
    echo "FAILED TESTS:"; printf '  - %s\n' "${FAILED_TESTS[@]}"; exit 1
fi
exit 0
