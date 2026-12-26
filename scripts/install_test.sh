#!/usr/bin/env bash
#
# install_test.sh — check the platform check, the release floor of macOS and
# Windows, and the apt package list built from install-dependencies and
# packages.
#
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=install.sh
source "${here}/install.sh"

failures=0

pass() { printf 'ok:   %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1"; failures=$((failures + 1)); }

# check_platform compares the goreleaser names detect_platform gives a runner:
# OS, ARCH, the archive extension and the binary's file name.
check_platform() {
  local runner_os="$1" runner_arch="$2" want="$3" got
  RUNNER_OS="$runner_os" RUNNER_ARCH="$runner_arch"
  OS="" ARCH="" EXT="" EXE=""
  detect_platform
  got="${OS} ${ARCH} ${EXT} ${EXE}"
  if [ "$got" != "$want" ]; then
    fail "${runner_os}/${runner_arch} -> ${got} (want ${want})"
  else
    pass "${runner_os}/${runner_arch} -> ${got}"
  fi
}

# check_platform_rejected expects detect_platform to stop with a message that
# contains want, so the job learns why it failed.
check_platform_rejected() {
  local runner_os="$1" runner_arch="$2" want="$3" out status
  set +e
  out="$(RUNNER_OS="$runner_os" RUNNER_ARCH="$runner_arch" detect_platform 2>&1)"
  status=$?
  set -e
  case "$status:$out" in
    0:*) fail "${runner_os}/${runner_arch} was accepted" ;;
    *"$want"*) pass "${runner_os}/${runner_arch} rejected: ${out}" ;;
    *) fail "${runner_os}/${runner_arch} failed without '${want}': ${out}" ;;
  esac
}

# check_packages compares APT_PACKAGES, joined by single spaces, with want.
check_packages() {
  local deps="$1" packages="$2" want="$3" got
  INPUT_INSTALL_DEPENDENCIES="$deps" INPUT_PACKAGES="$packages"
  APT_PACKAGES=()
  resolve_packages
  got="${APT_PACKAGES[*]+"${APT_PACKAGES[*]}"}"
  if [ "$got" != "$want" ]; then
    fail "deps=${deps} packages=$(printf '%q' "$packages") -> '${got}' (want '${want}')"
  else
    pass "deps=${deps} packages=$(printf '%q' "$packages") -> '${got}'"
  fi
}

# check_packages_count guards against a word being split or globbed: the
# number of array elements must match, not only the joined string.
check_packages_count() {
  local packages="$1" want="$2"
  INPUT_INSTALL_DEPENDENCIES="false" INPUT_PACKAGES="$packages"
  APT_PACKAGES=()
  resolve_packages
  if [ "${#APT_PACKAGES[@]}" -ne "$want" ]; then
    fail "packages=$(printf '%q' "$packages") -> ${#APT_PACKAGES[@]} element(s) (want ${want})"
  else
    pass "packages=$(printf '%q' "$packages") -> ${#APT_PACKAGES[@]} element(s)"
  fi
}

check_packages_rejected() {
  local packages="$1" out status
  set +e
  out="$(INPUT_INSTALL_DEPENDENCIES=true INPUT_PACKAGES="$packages" resolve_packages 2>&1)"
  status=$?
  set -e
  case "$status:$out" in
    0:*) fail "packages=$(printf '%q' "$packages") was accepted" ;;
    *'invalid package'*) pass "packages=$(printf '%q' "$packages") rejected" ;;
    *) fail "packages=$(printf '%q' "$packages") failed without naming the package: ${out}" ;;
  esac
}

check_platform Linux X64 "linux amd64 tar.gz kago"
check_platform Linux ARM64 "linux arm64 tar.gz kago"
check_platform Linux x86_64 "linux amd64 tar.gz kago"
check_platform Linux aarch64 "linux arm64 tar.gz kago"
check_platform macOS ARM64 "darwin arm64 tar.gz kago"
check_platform macOS X64 "darwin amd64 tar.gz kago"
check_platform Windows X64 "windows amd64 zip kago.exe"
check_platform Windows ARM64 "windows arm64 zip kago.exe"
check_platform_rejected "" X64 "unsupported runner OS"
check_platform_rejected FreeBSD X64 "unsupported runner OS: 'FreeBSD'"
check_platform_rejected Linux ARM "unsupported runner architecture"

# check_floor runs check_release_has_platform for a runner and a version and
# compares the outcome (ok or rejected) with want.
check_floor() {
  local runner_os="$1" version="$2" want="$3" got out status
  set +e
  out="$(
    RUNNER_OS="$runner_os" RUNNER_ARCH=X64
    detect_platform
    NUM_VERSION="$version" TAG="v${version}"
    check_release_has_platform 2>&1
  )"
  status=$?
  set -e
  got=ok
  if [ "$status" -ne 0 ]; then
    got=rejected
  fi
  if [ "$got" != "$want" ]; then
    fail "${runner_os} v${version} -> ${got} (want ${want}): ${out}"
  elif [ "$got" = rejected ] && [[ "$out" != *"from v0.12.0 on"* ]]; then
    fail "${runner_os} v${version} rejected without naming the first release: ${out}"
  else
    pass "${runner_os} v${version} -> ${got}"
  fi
}

check_floor Linux 0.1.0 ok
check_floor macOS 0.12.0 ok
check_floor macOS 0.12.1 ok
check_floor macOS 0.13.0 ok
check_floor macOS 1.0.0 ok
check_floor macOS 0.12.10 ok
check_floor Windows 0.12.0 ok
check_floor macOS 0.11.1 rejected
check_floor macOS 0.9.0 rejected
check_floor Windows 0.1.0 rejected
check_floor Windows 0.12.0-rc.1 rejected # a pre-release comes before its release
check_floor Windows 0.12.1-rc.1 ok
check_floor macOS 0.08.0 rejected       # leading zeros are not octal

# The package checks below run as on a Linux runner.
OS=linux
runtime="labwc xwayland wlr-randr mesa-vulkan-drivers"
check_packages true "" "$runtime"
check_packages true "x11-apps" "$runtime x11-apps"
check_packages true "  x11-apps   fonts-noto-cjk " "$runtime x11-apps fonts-noto-cjk"
check_packages true $'x11-apps\nfonts-noto-cjk\n' "$runtime x11-apps fonts-noto-cjk" # a YAML block scalar
check_packages true $'x11-apps\r\nfonts-noto-cjk' "$runtime x11-apps fonts-noto-cjk"
check_packages true $'x11-apps\tfonts-noto-cjk' "$runtime x11-apps fonts-noto-cjk"
check_packages false "" ""
check_packages false "x11-apps" "x11-apps"
check_packages true "libgtk-3-0t64:amd64" "$runtime libgtk-3-0t64:amd64"
check_packages true "x11-apps=7.7+11build4" "$runtime x11-apps=7.7+11build4"
check_packages true "g++ libstdc++6" "$runtime g++ libstdc++6"
check_packages_count "x11-apps fonts-noto-cjk" 2

# macOS and Windows install no apt packages, and asking for some fails
# instead of being ignored.
check_packages_on() {
  local runner_os="$1" packages="$2" want="$3" got out status
  set +e
  out="$(
    RUNNER_OS="$runner_os" RUNNER_ARCH=X64
    detect_platform
    INPUT_INSTALL_DEPENDENCIES=true INPUT_PACKAGES="$packages"
    APT_PACKAGES=()
    resolve_packages 2>&1
    printf '%d packages' "${#APT_PACKAGES[@]}"
  )"
  status=$?
  set -e
  got="$out"
  if [ "$status" -ne 0 ]; then
    got=rejected
  fi
  if [ "$got" != "$want" ]; then
    fail "${runner_os} packages=$(printf '%q' "$packages") -> ${got} (want ${want}): ${out}"
  else
    pass "${runner_os} packages=$(printf '%q' "$packages") -> ${got}"
  fi
}

check_packages_on macOS "" "0 packages"
check_packages_on macOS $' \n ' "0 packages"
check_packages_on Windows "" "0 packages"
check_packages_on macOS "x11-apps" rejected
check_packages_on Windows "fonts-noto-cjk" rejected
# A glob must stay a word and then be rejected, never expand to file names.
check_packages_rejected "*"
check_packages_rejected "fonts-*"
check_packages_rejected "-o"              # an apt-get option
check_packages_rejected "x11-apps --allow-unauthenticated"
check_packages_rejected 'x11-apps;id'     # shell syntax
# shellcheck disable=SC2016 # the command substitution must reach the check unexpanded
# shellcheck disable=SC2016 # the command substitution must reach the check unexpanded
check_packages_rejected '$(id)'
check_packages_rejected "X11-apps"        # Debian names are lower case
check_packages_rejected "a"               # at least two characters

# check_apt_calls runs install_packages with sudo and apt-get replaced by a
# recorder, and compares every call, one argument per line, with want.
check_apt_calls() {
  local label="$1" want="$2" got log
  log="$(mktemp)"
  # The recorders are only called through install_packages below.
  # shellcheck disable=SC2329
  sudo() {
    printf '<%s>' sudo "$@" >>"$log"
    printf '\n' >>"$log"
    # The first APT_FAIL_INSTALLS installs fail.
    if [ "$1" = timeout ] && [ "${APT_FAIL_INSTALLS:-0}" -gt 0 ]; then
      APT_FAIL_INSTALLS=$((APT_FAIL_INSTALLS - 1))
      return 1
    fi
  }
  # shellcheck disable=SC2329
  apt-get() { printf '<%s>' apt-get "$@" >>"$log"; printf '\n' >>"$log"; }
  # shellcheck disable=SC2329
  id() { printf '1001\n'; }
  install_packages >/dev/null
  unset -f sudo apt-get id
  got="$(cat "$log")"
  rm -f "$log"
  if [ "$got" != "$want" ]; then
    fail "${label}: apt calls"$'\n'"${got}"$'\n'"want"$'\n'"${want}"
  else
    pass "${label}: apt calls"
  fi
}

APT_PACKAGES=(labwc x11-apps)
apt_net="<-o><Acquire::http::Timeout=30><-o><Acquire::https::Timeout=30><-o><Acquire::Retries=3>"
check_apt_calls "two packages" "<sudo><apt-get>${apt_net}<update>
<sudo><timeout><600><env><DEBIAN_FRONTEND=noninteractive><apt-get>${apt_net}<install><-y><--no-install-recommends><labwc><x11-apps>"

# An install that fails (or hangs and is stopped) runs again, after dpkg
# finishes what the stopped one left.
APT_FAIL_INSTALLS=1
check_apt_calls "a failed install runs again" "<sudo><apt-get>${apt_net}<update>
<sudo><timeout><600><env><DEBIAN_FRONTEND=noninteractive><apt-get>${apt_net}<install><-y><--no-install-recommends><labwc><x11-apps>
<sudo><dpkg><--configure><-a>
<sudo><timeout><600><env><DEBIAN_FRONTEND=noninteractive><apt-get>${apt_net}<install><-y><--no-install-recommends><labwc><x11-apps>"
APT_FAIL_INSTALLS=0
APT_PACKAGES=()
check_apt_calls "no packages" ""
OS=darwin RUNNER_OS=macOS
APT_PACKAGES=(labwc)
check_apt_calls "macOS" ""
OS=linux

# check_retries runs gh_curl with a curl that fails with each of the exit codes in
# codes in turn (0 for a download that worked), and compares how often it ran
# and what gh_curl returned.
check_retries() {
  local codes="$1" want="$2" dir got status=0
  dir="$(mktemp -d)"
  printf '%s\n' "$codes" | tr ' ' '\n' >"${dir}/codes"
  (
    # shellcheck disable=SC2329  # gh_curl runs it.
    curl() {
      local code
      echo run >>"${dir}/runs"
      code="$(sed -n "$(wc -l <"${dir}/runs" | tr -d ' ')p" "${dir}/codes")"
      return "${code:-0}"
    }
    RETRY_WAIT=0 gh_curl https://example.invalid/
  ) || status=$?
  got="$(wc -l <"${dir}/runs" | tr -d ' ') runs, exit ${status}"
  rm -rf "$dir"
  if [ "$got" != "$want" ]; then
    fail "curl exits ${codes} -> ${got} (want ${want})"
  else
    pass "curl exits ${codes} -> ${got}"
  fi
}

check_retries "0" "1 runs, exit 0"
check_retries "35 56 0" "3 runs, exit 0"
check_retries "22" "1 runs, exit 22"
check_retries "35 35 35 35" "4 runs, exit 35"

if [ "$failures" -ne 0 ]; then
  printf '%d test(s) failed\n' "$failures" >&2
  exit 1
fi
printf 'all install tests passed\n'
