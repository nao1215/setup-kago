#!/usr/bin/env bash
#
# install.sh — download and install a prebuilt kago release binary, then, on
# Linux, the apt packages kago needs at run time.
#
# Runs as a composite-action step on GitHub-hosted runners. Release artifacts
# are produced by kago's goreleaser config, e.g.:
#   kago_0.12.1_linux_amd64.tar.gz
#   kago_0.12.1_darwin_arm64.tar.gz
#   kago_0.12.1_windows_amd64.zip
#   checksums.txt
set -euo pipefail

readonly OWNER="nao1215"
readonly REPO="kago"
readonly BINARY="kago"

# The headless compositor kago's Linux driver starts, and the Vulkan driver
# (lavapipe) it renders with. These are the dependencies of kago's .deb package.
readonly RUNTIME_PACKAGES=(labwc xwayland wlr-randr mesa-vulkan-drivers)
# Seconds one apt-get install may take before it is stopped and run again.
readonly APT_INSTALL_TIMEOUT=600

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log() { printf '%s\n' "==> $*"; }
die() { printf '%s\n' "ERROR: $*" >&2; exit 1; }

# Emit a GitHub Actions step output when running in Actions; harmless locally.
set_output() {
  local name="$1" value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$name" "$value" >>"$GITHUB_OUTPUT"
  fi
}

# curl wrapper that adds the GitHub token when available.
# Five retries without --retry-delay back off 1, 2, 4, 8 and 16 seconds: the
# release asset host has returned 504 for longer than three tries two seconds
# apart, failing a job on a download that worked a minute later.
gh_curl() {
  local args=(--fail --silent --show-error --location --retry 5 -H "X-GitHub-Api-Version: 2022-11-28")
  if [ -n "${INPUT_GITHUB_TOKEN:-}" ]; then
    args+=(-H "Authorization: Bearer ${INPUT_GITHUB_TOKEN}")
  fi
  local try status
  for try in 1 2 3 4; do
    status=0
    curl "${args[@]}" "$@" || status=$?
    case "$status" in
      # --retry leaves these out: no such host, no TLS connection, and a
      # connection cut while it sent or received. A 404 (22) is not tried again.
      6 | 35 | 52 | 55 | 56 | 92) ;;
      *) return "$status" ;;
    esac
    [ "$try" -eq 4 ] || sleep "$((try * ${RETRY_WAIT:-3}))"
  done
  return "$status"
}

extract_tag_name() {
  local body="$1" after
  case "$body" in
    *'"tag_name"'*)
      after="${body#*\"tag_name\"}"
      after="${after#*:}"
      after="${after#*\"}"
      printf '%s' "${after%%\"*}"
      ;;
    *)
      printf ''
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Resolve the runner into goreleaser's naming. Sets OS, ARCH, EXT (the archive
# extension) and EXE (the binary's file name).
# ---------------------------------------------------------------------------
detect_platform() {
  EXT="tar.gz"
  EXE="$BINARY"
  case "${RUNNER_OS:-}" in
    Linux) OS="linux" ;;
    macOS) OS="darwin" ;;
    Windows)
      OS="windows"
      EXT="zip"
      EXE="${BINARY}.exe"
      ;;
    *) die "unsupported runner OS: '${RUNNER_OS:-}' (expected Linux, macOS or Windows)" ;;
  esac

  case "${RUNNER_ARCH:-}" in
    X64|x86_64|amd64) ARCH="amd64" ;;
    ARM64|aarch64)    ARCH="arm64" ;;
    *) die "unsupported runner architecture: '${RUNNER_ARCH:-}' (expected X64 or ARM64)" ;;
  esac
}

# kago releases macOS and Windows binaries from this version on.
readonly FIRST_DESKTOP_VERSION="0.12.0"

# version_before reports whether the version $1 (X.Y.Z with an optional
# suffix) comes before $2 (X.Y.Z). A pre-release of $2 counts as before it.
version_before() {
  local a="$1" b="$2" i
  local core="${a%%[-+]*}"
  local -a x y
  IFS=. read -r -a x <<<"$core"
  IFS=. read -r -a y <<<"$b"
  for i in 0 1 2; do
    if ((10#${x[i]} != 10#${y[i]})); then
      ((10#${x[i]} < 10#${y[i]}))
      return
    fi
  done
  [[ "$a" == "$core"-* ]]
}

# check_release_has_platform stops before any download when the release
# predates the binaries for OS.
check_release_has_platform() {
  if [ "$OS" != "linux" ] && version_before "$NUM_VERSION" "$FIRST_DESKTOP_VERSION"; then
    die "kago ${TAG} has no ${RUNNER_OS} binary: kago releases one from v${FIRST_DESKTOP_VERSION} on. Use version: latest or v${FIRST_DESKTOP_VERSION} or later."
  fi
}

# ---------------------------------------------------------------------------
# Resolve the release tag (handles "latest", "v0.1.0" and "0.1.0").
# Sets TAG (with leading v) and NUM_VERSION (without leading v).
# ---------------------------------------------------------------------------
resolve_version() {
  local requested="${INPUT_VERSION:-latest}"
  requested="$(printf '%s' "$requested" | tr -d '[:space:]')"

  if [ -z "$requested" ] || [ "$requested" = "latest" ]; then
    log "Resolving latest kago release..."
    local body tag
    body="$(gh_curl "https://api.github.com/repos/${OWNER}/${REPO}/releases/latest")" \
      || die "failed to query the latest release from the GitHub API"
    # Extract tag_name without depending on jq.
    tag="$(extract_tag_name "$body")"
    [ -n "$tag" ] || die "could not determine the latest release tag (has kago been released yet?)"
    requested="$tag"
  fi

  # Normalize: TAG keeps the leading v, NUM_VERSION drops it.
  local num="${requested#v}"

  # kago tags are vMAJOR.MINOR.PATCH with an optional pre-release or build
  # suffix. Anything else (vv0.1.0, V0.1.0, Latest, 0.1) would otherwise be
  # turned into a tag that only fails later as a 404 for an asset nobody asked
  # for, and must not put arbitrary text into the download URL.
  local semver='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
  [[ "$num" =~ $semver ]] \
    || die "invalid version '${INPUT_VERSION:-}': expected \"latest\", vX.Y.Z or X.Y.Z (for example v0.1.0)"

  TAG="v${num}"
  NUM_VERSION="$num"
}

# ---------------------------------------------------------------------------
# Build the apt package list. Sets APT_PACKAGES (an array).
# ---------------------------------------------------------------------------
resolve_packages() {
  APT_PACKAGES=()
  if [ "${OS:-linux}" != "linux" ]; then
    # macOS and Windows need no compositor: kago drives the desktop itself.
    # Packages for the application cannot come from apt there.
    local rest="${INPUT_PACKAGES:-}"
    rest="${rest//[[:space:]]/}"
    [ -z "$rest" ] \
      || die "packages installs apt packages, which only Linux runners have; install the application another way on ${RUNNER_OS:-this runner}"
    return
  fi
  if [ "${INPUT_INSTALL_DEPENDENCIES:-true}" = "true" ]; then
    APT_PACKAGES=("${RUNTIME_PACKAGES[@]}")
  fi

  # Word splitting turns the space-separated input into apt arguments. Line
  # breaks count as spaces, so a YAML block scalar with one package per line
  # works too; `read` alone would stop at the first line. `read` does not
  # expand globs, and each word must look like a Debian package name
  # (optionally with :arch or =version), so the input cannot pass an option
  # such as `-o` to apt-get or run anything.
  local extra=() name input="${INPUT_PACKAGES:-}"
  input="${input//$'\r'/ }"
  input="${input//$'\n'/ }"
  read -r -a extra <<<"$input" || true
  local pkg='^[a-z0-9][a-z0-9+.-]+(:[a-z0-9-]+)?(=[A-Za-z0-9.+:~-]+)?$'
  for name in "${extra[@]+"${extra[@]}"}"; do
    [[ "$name" =~ $pkg ]] \
      || die "invalid package '${name}' in packages: expected space-separated Debian package names such as fonts-noto-cjk"
    APT_PACKAGES+=("$name")
  done
}

# ---------------------------------------------------------------------------
# Install APT_PACKAGES with apt-get.
# ---------------------------------------------------------------------------
install_packages() {
  if [ "${OS:-linux}" != "linux" ]; then
    log "Skipping apt packages (${RUNNER_OS:-this runner} needs no compositor)"
    return
  fi
  if [ "${#APT_PACKAGES[@]}" -eq 0 ]; then
    log "Skipping apt packages (install-dependencies: false, no packages)"
    return
  fi
  command -v apt-get >/dev/null 2>&1 \
    || die "apt-get is not available on this runner; set install-dependencies: false and install ${RUNTIME_PACKAGES[*]} yourself"

  # Containers often run as root without sudo.
  local sudo=()
  if [ "$(id -u)" -ne 0 ]; then
    sudo=(sudo)
  fi

  # A mirror that stops sending in the middle of a file left apt-get
  # waiting until the job timed out (39 minutes on a 61 MB font). Each
  # download gives up after 30 s without data and is tried again, and an
  # install that still hangs is stopped and run again, three times at most.
  local net=(-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=3)

  log "Installing apt packages: ${APT_PACKAGES[*]}"
  "${sudo[@]+"${sudo[@]}"}" apt-get "${net[@]}" update \
    || die "apt-get update failed"
  local attempt
  for attempt in 1 2 3; do
    if "${sudo[@]+"${sudo[@]}"}" timeout "${APT_INSTALL_TIMEOUT}" env DEBIAN_FRONTEND=noninteractive \
      apt-get "${net[@]}" install -y --no-install-recommends "${APT_PACKAGES[@]}"; then
      return
    fi
    log "apt-get install did not finish (attempt ${attempt} of 3)"
    "${sudo[@]+"${sudo[@]}"}" dpkg --configure -a || true
  done
  die "apt-get install failed for: ${APT_PACKAGES[*]}"
}

# ---------------------------------------------------------------------------
# Hash and unpack on every runner OS.
# ---------------------------------------------------------------------------
# sha256 prints the SHA-256 of a file the way sha256sum does. macOS runners
# have shasum and not always sha256sum.
sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  else
    shasum -a 256 "$1"
  fi
}

# extract unpacks a .tar.gz or .zip archive into a directory. Git Bash on a
# Windows runner has no unzip, and its GNU tar cannot read a zip; Windows' own
# tar.exe (bsdtar) can.
extract() {
  local archive="$1" dir="$2"
  case "$archive" in
    *.zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -q "$archive" -d "$dir" || die "could not unpack $(basename "$archive")"
      else
        local bsdtar
        bsdtar="$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")/System32/tar.exe"
        [ -x "$bsdtar" ] || die "cannot unpack $(basename "$archive"): neither unzip nor ${bsdtar} is available"
        "$bsdtar" -xf "$(cygpath -w "$archive")" -C "$(cygpath -w "$dir")" \
          || die "could not unpack $(basename "$archive")"
      fi
      ;;
    *) tar -xzf "$archive" -C "$dir" || die "could not unpack $(basename "$archive")" ;;
  esac
}

# ---------------------------------------------------------------------------
# Verify the archive against checksums.txt (SHA-256).
# ---------------------------------------------------------------------------
verify_checksum() {
  local archive="$1" checksums="$2" name="$3"
  local expected actual
  expected="$(grep -E "[[:space:]]\*?${name//./\\.}$" "$checksums" | awk '{print $1}' | head -n1)"
  [ -n "$expected" ] || die "checksum for ${name} not found in checksums.txt"

  actual="$(sha256 "$archive" | awk '{print $1}')" \
    || die "sha256sum failed to hash ${name}"

  # Normalize to lowercase for comparison.
  expected="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  actual="$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')"

  if [ "$expected" != "$actual" ]; then
    die "checksum mismatch for ${name}: expected ${expected}, got ${actual}"
  fi
  log "Checksum OK (${name})"
}

# ---------------------------------------------------------------------------
# Verify build provenance with the gh CLI (opt-in).
# ---------------------------------------------------------------------------
verify_attestation() {
  local archive="$1"
  command -v gh >/dev/null 2>&1 \
    || die "verify-attestation is enabled but the gh CLI is not available on this runner"
  if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
    die "verify-attestation is enabled but neither GH_TOKEN nor GITHUB_TOKEN is set"
  fi
  log "Verifying build provenance with gh attestation verify..."
  gh attestation verify "$archive" --repo "${OWNER}/${REPO}" \
    || die "build provenance verification failed for $(basename "$archive")"
  log "Attestation OK"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  detect_platform
  resolve_version
  check_release_has_platform
  resolve_packages

  local archive_name="${BINARY}_${NUM_VERSION}_${OS}_${ARCH}.${EXT}"
  local base_url="https://github.com/${OWNER}/${REPO}/releases/download/${TAG}"

  log "Installing ${BINARY} ${TAG} (${OS}/${ARCH})"

  # NOT `local`: the EXIT trap fires after main() returns, when a local would
  # already be out of scope — under `set -u` that made the trap itself fail,
  # turning every successful install into a nonzero exit. ${workdir:-} keeps
  # the trap safe even if mktemp itself failed.
  workdir="$(mktemp -d)"
  trap 'rm -rf "${workdir:-}"' EXIT

  local archive_path="${workdir}/${archive_name}"
  local checksums_path="${workdir}/checksums.txt"
  # checksums.txt is fetched while the archive downloads rather than after it:
  # each download is a request and a redirect to the asset host, and waiting
  # for one before starting the other added those round trips to every job.
  local checksums_pid=""
  if [ "${INPUT_VERIFY_CHECKSUM:-true}" = "true" ]; then
    gh_curl -o "$checksums_path" "${base_url}/checksums.txt" &
    checksums_pid=$!
  fi
  log "Downloading ${base_url}/${archive_name}"
  gh_curl -o "$archive_path" "${base_url}/${archive_name}" \
    || die "failed to download ${archive_name}. Does release ${TAG} exist with this arch?"

  if [ -n "$checksums_pid" ]; then
    wait "$checksums_pid" \
      || die "verify-checksum is enabled but checksums.txt could not be downloaded for ${TAG}"
    verify_checksum "$archive_path" "$checksums_path" "$archive_name"
  else
    log "Checksum verification disabled by input (verify-checksum: false)"
  fi

  if [ "${INPUT_VERIFY_ATTESTATION:-false}" = "true" ]; then
    verify_attestation "$archive_path"
  fi

  local extract_dir="${workdir}/extracted"
  mkdir -p "$extract_dir"
  extract "$archive_path" "$extract_dir"

  local src_bin
  src_bin="$(find "$extract_dir" -type f -name "$EXE" | head -n1)"
  [ -n "$src_bin" ] || die "binary '${EXE}' not found inside ${archive_name}"

  # The compositor packages come after the binary: a wrong version or a failed
  # checksum stops the job before the slow apt-get update.
  install_packages

  # Determine install directory.
  local install_dir="${INPUT_INSTALL_DIR:-}"
  if [ -z "$install_dir" ]; then
    install_dir="${HOME}/.kago/bin"
  fi
  if [ "$OS" = "windows" ]; then
    install_dir="$(cygpath -u "$install_dir")"
  fi
  mkdir -p "$install_dir"

  local dest_bin="${install_dir}/${EXE}"
  cp "$src_bin" "$dest_bin"
  chmod +x "$dest_bin"

  # Later steps on Windows may run in PowerShell or cmd, which read Windows
  # paths only.
  local shown_dir="$install_dir" shown_bin="$dest_bin"
  if [ "$OS" = "windows" ]; then
    shown_dir="$(cygpath -w "$install_dir")"
    shown_bin="$(cygpath -w "$dest_bin")"
  fi

  if [ "${INPUT_ADD_TO_PATH:-true}" = "true" ] && [ -n "${GITHUB_PATH:-}" ]; then
    printf '%s\n' "$shown_dir" >>"$GITHUB_PATH"
  fi

  log "Installed ${EXE} -> ${shown_bin}"

  set_output "version" "$TAG"
  set_output "bin-path" "$shown_bin"
  set_output "install-dir" "$shown_dir"
}

# Only run when executed directly, so tests can source the functions above.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
