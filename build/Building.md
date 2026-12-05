Building Easy-RSA 3
===

This document serves as the packaging and release reference.

Build Scripts
---

There are two build scripts available:

  * `build/build-dist.sh` -- the original POSIX shell packager
  * `build/build-dist-v2.sh` -- improved bash packager with release automation

The v2 script is recommended for new releases. It is a superset of the
original and adds version auto-detection, GitHub release management, artifact
signing, verification, and OpenSSL binary management.

Quick Start
---

Build a distribution package (version auto-detected from ChangeLog + tags):

    ./build/build-dist-v2.sh --dist-clean

Build with an explicit version:

    ./build/build-dist-v2.sh --version=3.2.7 --dist-clean

Build, sign, and create a draft GitHub pre-release:

    ./build/build-dist-v2.sh --draft --dist-clean

Publish a draft release when ready:

    ./build/build-dist-v2.sh -p

Preview what would happen without making changes:

    ./build/build-dist-v2.sh --draft --dry-run

Using the v2 buildscript
---

### Version Detection

When no `--version` is given, the script auto-detects the next version:

 1. Scans the ChangeLog for the first version without a matching git tag
 2. Falls back to bumping the latest tag's patch number

Override with `--bump=major|minor|patch` to control the increment level.

### Build Modes

**Default build** (`./build/build-dist-v2.sh`):
Stages files, creates archives (.tgz for Unix, .zip for Windows).
Optionally signs with `--sign`. If a GitHub draft release exists for the
detected version, the script offers to update its assets and publish it —
this is the normal path to turn a draft into a tagged release.

**Draft release** (`--draft`):
Performs a full build with GPG signing (auto-enabled), then:

 * Updates the ChangeLog date for the release version
 * Commits the ChangeLog update
 * Pushes commits to origin (no tag is created yet)
 * Creates a draft pre-release on GitHub with all artifacts attached:
   - `.tgz` and `.zip` archives
   - `.sig` GPG detached signatures
   - `.sha256` checksum file

The git tag is **not** created during `--draft`. GitHub records the target
commit and will create the tag only when the release is published. This
allows iterating on a draft (pushing bug-fix commits, re-running `--draft`)
without baking in a tag prematurely.

Reruns are safe: if a draft already exists, `--draft` updates its title,
notes, target commit, and replaces the attached assets. If the existing
release has been published, the script warns and asks for confirmation.

**Publish** (`-p` or `--publish`):
Finds an existing draft release on GitHub, regenerates release notes,
updates the target to the current HEAD, and publishes it. The git tag is
created by GitHub at publish time and fetched locally afterward.

**Verify** (`--verify`):
Checks existing artifacts in the dist-staging directory:

 * Confirms all expected archives are present
 * Validates GPG signatures against their `.sig` files
 * Verifies SHA256 checksums against the `.sha256` file
 * Prints a pass/fail summary

**Refresh OpenSSL** (`--refresh-openssl`):
Updates the Windows OpenSSL binaries in `distro/windows/win32/` and
`distro/windows/win64/`. Looks for the latest `openssl-*.zip` in `$HOME`
(produced by `build_openssl_v2.sh`), or accepts a specific path:

    ./build/build-dist-v2.sh --refresh-openssl=/path/to/openssl-3.6.0.zip

### All Options

```
Build options:
  --version=X       Set version string (default: auto-detect)
  --bump=LEVEL      Auto-bump: major, minor, or patch (default: patch)
  --dist-root=X     Base output directory (default: dist-staging); version is
                    appended automatically (e.g. dist-staging-3.2.8)
  --src-root=X      Git source root (default: .)
  --bin-dest=X      Where to place final archives (default: .)
  --no-windows      Skip Windows builds
  --no-unix         Skip Unix build
  --no-compress     Skip archive creation (staging only)
  --sign            GPG-sign archives and generate SHA256 checksums
  --use-local       Build from the local working tree instead of a fresh
                    clone from origin (default: clone)
  --dist-clean      Full wipe of DIST_ROOT (default: incremental clean that
                    preserves build logs and only removes staging subdirs)

Release options:
  --draft           Build, sign, push, and create/update a draft pre-release on
                    GitHub. No tag created; tag deferred to publish time.
  -p, --publish     Publish an existing draft release. Tag created at publish.
  --force           Skip dirty-tree and confirmation checks

Maintenance options:
  --verify              Verify GPG signatures and SHA256 checksums
  --refresh-openssl     Update Windows OpenSSL binaries from $HOME
  --refresh-openssl=X   Update from a specific zip file

Other:
  --dry-run         Show what would happen without doing it
  -h, --help        Show help
```

### Prerequisites

Required:

 * `git`, `sed`, `tar`, `zip` -- for building distributions
 * `gpg` -- for signing (required with `--sign` and `--draft`)
 * `gh` -- GitHub CLI (required for `--draft` and `--publish`)

Optional:

 * `python3` with the `markdown` module -- converts .md to .html for Windows
 * `unix2dos` -- converts line endings for Windows text files

The script checks for all prerequisites at startup and provides
platform-specific install commands (Homebrew on macOS, apt/dnf on Linux).

Release Checklist
---

Before tagging a release, verify:

 * ChangeLog updated with version, date, and feature changes
 * All CI checks passing on master
 * Windows OpenSSL binaries are current (`--refresh-openssl`)

Typical release workflow:

    # 1. Update OpenSSL binaries if needed
    ./build/build-dist-v2.sh --refresh-openssl
    git add distro/windows/ && git commit -m "Update OpenSSL to 3.x.x"

    # 2. Build, sign, and create draft release
    ./build/build-dist-v2.sh --draft --dist-clean

    # 3. Verify artifacts
    ./build/build-dist-v2.sh --verify

    # 4. Test the draft release, then publish
    ./build/build-dist-v2.sh -p

Using the original buildscript
---

build/build-dist.sh prepares a release-ready tarball from the current source
tree. Ensure a clean checkout (remove your left-over temp files) and verify
release changes are in order:

 * ChangeLog updated for version, date, & feature changes
 * Release-tag prepared in git

When ready, set a match version on the tarball & inside dir with:

    ./build/build-dist.sh --version=3.2.1

For development use, omitting the --version param creates by default a
`git-development` version.

Windows Build Extras
---

When the build-script is updated to support Windows, this section will be
updated to match.

Note that Windows builds require external binary files from the unxutils and
mksh/Win32 projects which are not included in the Easy-RSA source tree. Starting
with a basic build dir from earlier, proceed as follows.

1. Copy everything from `distro/windows/` into the target dir root. Make sure
   that text files follow the Windows EOL convention (CR+LF) -- a git checkout
   of the source project on Windows generally does this for you already.

2. Convert the .md readme/doc files into html for easier viewing by Windows
   clients. One option using the python3 `markdown` module is:

    find ./ -name '*.md' | while read f
    do
      python3 -m markdown "$f"  "${f/.md/.html}"
      rm "$f"
    done

3. Copy mksh.exe from the mksh/Win32 project into the target dir named exactly
   `bin/sh.exe` (note the name difference.)

4. Copy the following files from the unxutils project into the target `/bin/`
   dir. Files marked with [+] are optional in unofficial builds and serve only
   to make the shell environment more usable for users.

   * awk.exe
   * cat.exe
   * cp.exe
   * diff.exe [+]
   * grep.exe [+]
   * ls.exe [+]
   * md5sum.exe [+]
   * mkdir.exe
   * mv.exe [+]
   * printf.exe
   * rm.exe
   * sed.exe [+]
   * which.exe

5. Zip up the target directory for release distribution.
