# setup-kago

[![Test](https://github.com/nao1215/setup-kago/actions/workflows/test.yml/badge.svg)](https://github.com/nao1215/setup-kago/actions/workflows/test.yml)
[![Gitleaks](https://github.com/nao1215/setup-kago/actions/workflows/gitleaks.yml/badge.svg)](https://github.com/nao1215/setup-kago/actions/workflows/gitleaks.yml)
[![Trivy](https://github.com/nao1215/setup-kago/actions/workflows/trivy.yml/badge.svg)](https://github.com/nao1215/setup-kago/actions/workflows/trivy.yml)
[![GitHub Marketplace](https://img.shields.io/badge/GitHub%20Marketplace-setup--kago-blue?logo=github)](https://github.com/marketplace/actions/setup-kago)
[![License](https://img.shields.io/github/license/nao1215/setup-kago)](./LICENSE)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/nao1215/setup-kago/badge)](https://scorecard.dev/viewer/?uri=github.com/nao1215/setup-kago)

GitHub Action to install [kago](https://github.com/nao1215/kago), a GUI
regression testing tool, and on Linux the headless compositor it runs
applications in.

It downloads a prebuilt release binary, so the workflow needs no Go setup or
`go build`. It runs on Linux, macOS and Windows runners (amd64 and arm64). On
Linux it also installs `labwc`, `xwayland`, `wlr-randr` and
`mesa-vulkan-drivers` with apt.

## Quick start

```yaml
- uses: nao1215/setup-kago@v0
- run: kago run tests/screens
```

`kago` is now on `PATH`. On Linux the runner can start applications under
kago's headless compositor, so no display or `xvfb` is needed.

## macOS and Windows

```yaml
runs-on: macos-latest # or windows-latest
steps:
  - uses: nao1215/setup-kago@v0
  - run: kago run tests/screens
```

On macOS and Windows, kago drives the runner's own desktop, so the action
installs only the binary. Install the application under test in another
step, because `packages` installs apt packages and fails on these runners.
kago publishes macOS and Windows binaries from v0.12.0 on, so an older
`version` fails before any download.

GitHub-hosted macOS and Windows runners start with a 1024x768 desktop, and
the window with its title bar must fit on it. See
[kago's install guide](https://nao1215.github.io/kago/install/) for what
macOS and Windows need.

## Install the application under test

```yaml
- uses: nao1215/setup-kago@v0
  with:
    packages: x11-apps fonts-noto-cjk
```

On Linux, `packages` takes more apt packages, separated by spaces or line
breaks, and installs them in the same `apt-get install` as the compositor.
Each word must be a Debian package name, optionally with `:arch` or
`=version`; anything else, such as `-o` or `*`, fails the step.

## Pin a version

```yaml
- uses: nao1215/setup-kago@v0
  with:
    version: v0.1.0 # default: latest
```

Pin an exact version so a new kago release cannot change what your workflow
installs. The version must be `latest`, `vX.Y.Z` or `X.Y.Z` (a pre-release suffix such as
`-rc.1` is allowed). Anything else, such as `V0.1.0` or `0.1`, fails the step
before any download.

## Inputs

| Name                   | Default               | Description                                                                 |
| ---------------------- | --------------------- | --------------------------------------------------------------------------- |
| `version`              | `latest`              | Release to install: `latest`, `v0.1.0`, or `0.1.0`.                         |
| `install-dependencies` | `true`                | Linux only: install `labwc`, `xwayland`, `wlr-randr` and `mesa-vulkan-drivers` with apt. |
| `packages`             | `""`                  | Linux only: more apt packages, space-separated. Installed even when `install-dependencies` is `false`. |
| `github-token`         | `${{ github.token }}` | Token for API requests / downloads (avoids rate limiting).                  |
| `install-dir`          | `$HOME/.kago/bin`     | Where to install the binary. Added to `PATH`.                               |
| `verify-checksum`      | `true`                | Verify the archive against `checksums.txt` (SHA-256).                       |
| `verify-attestation`   | `false`               | Verify build provenance with `gh attestation verify` (opt-in).              |
| `add-to-path`          | `true`                | Add the install directory to `PATH`. Set `false` for outputs only.          |

The apt packages are installed with `sudo apt-get update` and
`sudo apt-get install -y --no-install-recommends` (without `sudo` when the job
runs as root). Set `install-dependencies: false` on a runner that already has
them.

## Outputs

| Name          | Description                                       |
| ------------- | ------------------------------------------------- |
| `version`     | Installed version (e.g. `v0.1.0`).                |
| `bin-path`    | Absolute path to the `kago` binary.               |
| `install-dir` | Directory the binary was installed into.          |

## Verification behavior

The action fails when an enabled verification cannot be completed:

- `verify-checksum: true` (default): the install fails if `checksums.txt` cannot
  be downloaded, if the archive is missing from it, or if the SHA-256 does not
  match. Set `verify-checksum: false` to skip the check entirely.
- `verify-attestation: true`: the install fails if the `gh` CLI is unavailable,
  if neither `GH_TOKEN` nor `GITHUB_TOKEN` is set, or if `gh attestation verify`
  fails.

Both checks run before apt, so a bad download stops the job before
`apt-get update`.

The action derives release asset names (`kago_<version>_<os>_<arch>.tar.gz`,
and `.zip` on Windows) from kago's [goreleaser](https://goreleaser.com/) config. If kago's release
naming changes, this action must be updated to match.

## Approve screenshots from CI

Screenshots depend on fonts, the Mesa version and the toolkit version, so
approve them on the runner that compares them. kago writes every screenshot it
captures, passed or failed, to `.kago/__screens__/` in the layout of the
approved images. Upload `.kago` as an artifact:

```yaml
- uses: nao1215/setup-kago@v0
- run: kago run tests/screens
- if: always()
  uses: actions/upload-artifact@v7
  with:
    name: screens
    path: .kago
    include-hidden-files: true
    if-no-files-found: error
```

When a shot fails, download the `screens` artifact, copy its `__screens__`
directory over the one next to your specs, review the changed images, and
commit them. `.kago/report.html` shows the approved image, the actual capture
and the difference. See [kago's CI guide](https://nao1215.github.io/kago/ci/)
for details.

## Maintainer release flow

1. Run the `PrepareRelease` workflow from the Actions tab with `vX.Y.Z` (or `X.Y.Z`).
1. Open the draft GitHub release it creates, tick `Publish this Action to the GitHub Marketplace`, then publish it.
1. After publish, `SyncReleaseTags` moves the floating `vX` and `vX.Y` tags (for example `v0` and `v0.1`) to that release. The full release tag (`v0.1.1`, `v0.1.2`, ...) never moves.

## Testing

| Technique | Bug class caught here |
|---|---|
| [Version input boundaries](scripts/version_test.sh) | `latest`, empty, whitespace, `v`-less and pre-release inputs resolving to the wrong tag |
| [Platform and apt packages](scripts/install_test.sh) | Wrong asset name or binary name for a runner, a macOS / Windows release requested before v0.12.0, apt packages requested on macOS / Windows, `packages` split, globbed or passing options to `apt-get` |
| [Release tag normalization](scripts/release_meta_test.sh) | Floating `vX` / `vX.Y` tags computed from a malformed release tag |
| [Real-runner installs](.github/workflows/test.yml) | Asset naming, extraction, checksum and `PATH` breakage on Linux amd64 / arm64, macOS and Windows; a compositor that does not start (an [xeyes spec](testdata/xeyes.kago.yaml) is approved and then compared); a desktop kago cannot drive (an [IDLE spec](testdata/idle.kago.yaml) on macOS and Windows); pinned versions installing something else; and a missing release, a malformed version or a release without a binary for the runner passing silently |

## License

[MIT](./LICENSE) © CHIKAMATSU Naohiro
