# release-tools

Shared release and installation tooling for the Rust tools of
[MathiasCodes](https://github.com/MathiasCodes):

- `.github/workflows/rust-ci.yml`: reusable CI (checks, build and tests per target)
- `.github/workflows/rust-release.yml`: reusable release workflow, started by a version tag
- `install-tool.sh` / `install-tool.ps1`: install and update a tool from its GitHub release, per user, without admin rights

Why it is built this way, and the decisions behind it:
[docs/deployment-concept.md](docs/deployment-concept.md).

## Using the workflows in a tool repository

Reference the workflows by a tag of this repository (`@v1`), never by a branch.
Repositories that pin every action to a commit SHA (Sinota) pin these
workflows the same way, with the tag as a comment, and use the same commit in
CI and release:

```yaml
    uses: MathiasCodes/release-tools/.github/workflows/rust-release.yml@<commit-sha> # v1.0.0
```

### CI

`.github/workflows/ci.yml`:

```yaml
name: CI
on: [push, pull_request]
permissions:
  contents: read
jobs:
  ci:
    uses: MathiasCodes/release-tools/.github/workflows/rust-ci.yml@v1
```

| Input | Default | Meaning |
|---|---|---|
| `targets` | `["x86_64-pc-windows-msvc", "x86_64-unknown-linux-gnu"]` | Target triples to build and test, each natively on its own runner |
| `toolchain` | `stable` | Rust toolchain |
| `check-script` | `./check.sh` | Check script run on Linux; if `./check.sh` does not exist, `cargo fmt`, `clippy` and `test` run instead |
| `cargo-deny` | `false` | Install cargo-deny for the check script |
| `linux-packages` | empty | apt packages needed to build on Linux |

### Release

`.github/workflows/release.yml`:

```yaml
name: Release
on:
  push:
    tags: ['v[0-9]+.[0-9]+.[0-9]+*']
permissions:
  contents: write
  id-token: write
  attestations: write
jobs:
  release:
    uses: MathiasCodes/release-tools/.github/workflows/rust-release.yml@v1
    with:
      binary: repmon
```

The three permissions are needed in private repositories too, because the
called workflow requests them; attestations are only created for public
repositories.

To release, commit the new version in `Cargo.toml` and `Cargo.lock`, then:

```bash
git tag -a v1.2.0 -m "Release 1.2.0"
git push origin v1.2.0
```

The workflow checks that the tag matches the package version, that the
tagged commit is on the default branch and that no release exists yet. It
builds and tests every target, packages flat archives
(`<binary>-<version>-<target>.zip|.tar.gz` with the binary, `README.md` and
`LICENSE` at the root), creates a draft release with the archives and
`SHA256SUMS`, and publishes it once everything succeeded. Versions with a
pre-release suffix (`v1.2.0-rc.1`) become GitHub pre-releases.

If a run fails, delete the draft release (if any) and the tag, fix the
problem and tag again:

```bash
git push --delete origin v1.2.0
git tag -d v1.2.0
```

| Input | Default | Meaning |
|---|---|---|
| `binary` | required | Binary target to release |
| `package` | `binary` | Cargo package containing the binary |
| `display-name` | `binary` | Name in the release title |
| `kind` | `cli` | `app` makes `install-tool` use the app layout, see below |
| `targets` | Windows and Linux x86_64 | Target triples to build |
| `toolchain` | `stable` | Rust toolchain |
| `run-tests` | `true` | Run `cargo test` on each target first |
| `version-check` | `true` | Require `<binary> --version` to print `<binary> <version>` |
| `require-static-vcruntime` | `true` | Fail if a Windows binary imports `VCRUNTIME140.dll` (link it statically with `static_vcruntime`) |
| `max-binary-size-mb` | `0` (off) | Fail if the binary is larger |
| `archive-name` | `{binary}-{version}-{target}` | Archive name without extension |
| `bare-binary` | `false` | Also upload the bare binary (single target only) |
| `extra-files` | empty | Extra archive files, see below |
| `linux-packages` | empty | apt packages needed to build on Linux |

`extra-files` takes one entry per line: `[linux:|windows:] <glob> [=> <dest>]`.
An OS prefix limits the entry to that OS. Without a destination, the path
relative to the repository root is kept; a destination ending in `/` is a
directory, otherwise a file name. Linux apps put desktop entries and icons
under `share/`, which `install-tool.sh` installs for apps; `@BINARY@` in a
desktop entry is replaced with the installed binary path:

```yaml
      extra-files: |
        linux: resources/linux/*.desktop => share/applications/
        linux: resources/cheatbox.svg => share/icons/hicolor/scalable/apps/io.github.cheatbox.Cheatbox.svg
```

Apps (tray or GUI tools) set `kind: app`. The archive then contains an
`install-tool.json` with `{"kind": "app"}`, so the installer uses the app
layout without `--app`. CLI archives get no such file:

```yaml
      binary: vpn-watch
      kind: app
```

winstow keeps the asset names its WinGet manifests use:

```yaml
      binary: winstow
      targets: '["x86_64-pc-windows-msvc"]'
      archive-name: 'winstow-v{version}-windows-x64'
      bare-binary: true
      max-binary-size-mb: 5
```

## Installing tools

```bash
./install-tool.sh MathiasCodes/repmon-rust          # latest release
./install-tool.sh MathiasCodes/repmon-rust 1.2.0    # specific version
./install-tool.sh --restart MathiasCodes/vpn-watch
./install-tool.sh --from-file target/docker-windows/release/vpn-watch.exe
./install-tool.sh --all                             # update everything installed
./install-tool.sh --list
```

```powershell
pwsh install-tool.ps1 MathiasCodes/repmon-rust
pwsh install-tool.ps1 MathiasCodes/vpn-watch -Restart
pwsh install-tool.ps1 -All
```

| Kind | Windows | Linux |
|---|---|---|
| CLI tool | `~\.local\bin\<binary>.exe` | `~/.local/bin/<binary>` |
| App | `%LOCALAPPDATA%\Programs\<binary>\` and a Start-menu shortcut | `~/.local/bin/<binary>` and `share/` files in `~/.local/share` |

The kind comes from `--app` or `--cli` (`-App`, `-Cli`), otherwise from an
existing installation of the tool, otherwise from the release (`kind` input
above); without any of these the tool is installed as a CLI tool. Updates
therefore keep the kind without a switch. A switch against an existing
installation moves the tool: the new kind is installed, the old installation
(files, receipt, Start-menu shortcut or desktop entries) removed. A tool
found installed as both kinds is not updated until a switch says which one
to keep.

`INSTALL_TOOL_BIN_DIR` and `INSTALL_TOOL_APP_DIR` override the directories.
Private repositories need a token: `GH_TOKEN` or `GITHUB_TOKEN`, otherwise
the token Git's credential helper (Git Credential Manager) stores for
`github.com`, requested without prompting.

`install-tool.sh` needs `curl`, `jq`, `sha256sum`, enhanced `getopt` and
`tar` (Linux) or `unzip` (Git Bash); `install-tool.ps1` needs PowerShell 7
only. Both scripts write and read the same receipts
(`.<binary>.install.json` beside the installed binary).

## Versioning of this repository

Releases are tagged `v1.x.y`; the first, `v1.0.0`, was confirmed by the
Sinota 0.190.0 release. Tool repositories reference `@v1` (or a pinned
commit SHA). Compatible changes get a new `v1.x.y` tag and move the `v1` tag
forward (`git tag -f v1 && git push -f origin v1`); incompatible changes to
inputs or archive layout get `v2`.
