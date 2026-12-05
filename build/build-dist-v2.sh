#!/usr/bin/env bash
# shellcheck disable=SC2162
set -euo pipefail

# Easy-RSA 3 distribution packager (v2)
#
# Builds ready-to-use tarball/zip packages for Unix and Windows,
# with optional GitHub draft release creation and publishing.
#
# Usage:
#   ./build/build-dist-v2.sh                              # auto-detect version, build
#   ./build/build-dist-v2.sh --version=3.2.7               # explicit version
#   ./build/build-dist-v2.sh --bump=minor                  # auto-bump minor: 3.2.6 → 3.3.0
#   ./build/build-dist-v2.sh --draft                       # build, sign, draft GH release
#   ./build/build-dist-v2.sh --draft --sign                # build, sign, draft GH release
#   ./build/build-dist-v2.sh -p                            # publish existing draft release
#   ./build/build-dist-v2.sh --verify                      # verify existing artifacts
#   ./build/build-dist-v2.sh --refresh-openssl             # update Windows OpenSSL binaries
#   ./build/build-dist-v2.sh --refresh-openssl=/path/to.zip
#   ./build/build-dist-v2.sh --dry-run                     # show what would happen
#
# Requires: git, sed, tar, zip
# Optional: gpg (--sign/--draft), python3+markdown (windows html docs),
#           unix2dos (windows line endings), gh (--draft / --publish)

# ── Resolve repo root ───────────────────────────────────────────────────────
# The script can be invoked from anywhere; it always operates from the repo root.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

# ── Defaults ─────────────────────────────────────────────────────────────────
VERSION=""
PRODUCT="EasyRSA"
DIST_ROOT="dist-staging"
SRC_ROOT="."
BIN_DEST="."
BUMP=""
SKIP_WIN=false
SKIP_UNIX=false
SKIP_ZIP=false
SKIP_TAR=false
SKIP_SIGN=true
DISTCLEAN=""
MODE="build"           # build | draft | publish | verify | refresh-openssl
DRY_RUN=false
FORCE=false
OPENSSL_ZIP=""          # path for --refresh-openssl
USE_LOCAL=false         # --use-local to build from working tree instead of fresh clone
CLONE_DIR=""            # set at runtime: temp dir for fresh clone (cleaned up on exit)
ENABLE_LOG=true         # write a build log (--no-log to disable)
BUILD_LOG=""            # set at runtime: build/build-<ver>.log
ORIG_ARGS=""            # original CLI arguments, saved for log header

# ── Color / formatting ──────────────────────────────────────────────────────
if [[ -t 1 ]]; then
    BOLD=$'\033[1m'
    DIM=$'\033[2m'
    RED=$'\033[31m'
    GREEN=$'\033[32m'
    YELLOW=$'\033[33m'
    CYAN=$'\033[36m'
    RESET=$'\033[0m'
else
    BOLD="" DIM="" RED="" GREEN="" YELLOW="" CYAN="" RESET=""
fi

_log() {
    # Write to build log (fd 3) if logging is active, stripping ANSI codes
    if [[ -n "$BUILD_LOG" ]]; then
        printf '%s\n' "$*" | sed $'s/\033\\[[0-9;]*m//g' >&3
    fi
}

info()    { printf '%s[INFO]%s  %s\n'  "$CYAN"   "$RESET" "$*"; _log "[INFO]  $*"; }
ok()      { printf '%s[ OK ]%s  %s\n'  "$GREEN"  "$RESET" "$*"; _log "[ OK ]  $*"; }
warn()    { printf '%s[WARN]%s  %s\n'  "$YELLOW" "$RESET" "$*" >&2; _log "[WARN]  $*"; }
err()     { printf '%s[ ERR]%s  %s\n'  "$RED"    "$RESET" "$*" >&2; _log "[ ERR]  $*"; }
section() { printf '\n%s══ %s ══%s\n'  "$BOLD"   "$*"     "$RESET"; _log ""; _log "══ $* ══"; }

log_env() {
    _log "════════════════════════════════════════════════════════"
    _log "Build Log: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    _log "════════════════════════════════════════════════════════"
    # Lines between PRIVATE markers are stripped from the published log
    _log "#[PRIVATE]"
    _log "OS:           $(uname -srm 2>/dev/null || echo 'N/A')"
    _log "Host:         $(hostname 2>/dev/null || echo 'N/A')"
    _log "Bash:         ${BASH_VERSION}"
    _log "Arguments:    $ORIG_ARGS"
    _log "#[/PRIVATE]"
    _log "Git branch:   $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 'N/A')"
    _log "Git HEAD:     $(git rev-parse --short HEAD 2>/dev/null || echo 'N/A')"
    _log "Version:      ${VERSION}"
    _log "Mode:         ${MODE}"
    if [[ "$USE_LOCAL" == true ]]; then
        _log "Source:       local working tree"
    else
        _log "Source:       fresh clone from origin"
    fi
    _log "════════════════════════════════════════════════════════"
    _log ""
}

log_footer() {
    local exit_code=$?
    if [[ -n "$BUILD_LOG" ]]; then
        _log ""
        _log "════════════════════════════════════════════════════════"
        _log "Exit status:  ${exit_code}"
        _log "Elapsed:      $(elapsed "$SCRIPT_START")"
        _log "Log file:     ${BUILD_LOG}"
        _log "════════════════════════════════════════════════════════"
        exec 3>&-
    fi
    # Clean up temp clone
    if [[ -n "$CLONE_DIR" && -d "$CLONE_DIR" ]]; then
        rm -rf "$CLONE_DIR"
    fi
}

init_logging() {
    if [[ "$ENABLE_LOG" != true ]]; then
        return
    fi
    local ver_slug="${VERSION:-unknown}"
    BUILD_LOG="build/build-${ver_slug}.log"
    exec 3>"$BUILD_LOG"
    log_env
    info "Build log: ${BUILD_LOG}"
}

die() {
    err "$1"
    exit "${2:-1}"
}

elapsed() {
    local secs=$(( $(date +%s) - $1 ))
    printf '%dm %02ds' $((secs / 60)) $((secs % 60))
}

# ── Usage ────────────────────────────────────────────────────────────────────
usage() {
    cat << 'EOF'
Easy-RSA distribution builder (v2)

Usage: ./build/build-dist-v2.sh [OPTIONS]

Build options:
  --version=X       Set version string (default: auto-detect from ChangeLog/tags)
  --bump=LEVEL      Auto-bump version: major, minor, or patch (default: patch)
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
                    GitHub. No tag is created; the tag is deferred to publish
                    time. Reruns update the existing draft. (requires gpg, gh)
  -p, --publish     Publish an existing draft release on GitHub. The git tag is
                    created by GitHub at publish time.
  --force           Skip dirty-tree and confirmation checks

Maintenance options:
  --verify              Verify GPG signatures and SHA256 checksums on existing
                        artifacts in DIST_ROOT
  --refresh-openssl     Update Windows OpenSSL binaries in distro/windows/ from
                        the latest zip in $HOME (from build_openssl_v2.sh)
  --refresh-openssl=X   Same, but use a specific zip file path

Other:
  --dry-run         Show what would happen without doing it
  --no-log          Disable build logging (enabled by default)
  -h, --help        Show this help
EOF
    exit 0
}

# ── Ask before dangerous things ──────────────────────────────────────────────
confirm() {
    local prompt="$1"
    if [[ "$FORCE" == true ]] || [[ -n "${2:-}" ]]; then
        return 0
    fi
    printf '%s (y/n): ' "$prompt"
    read r
    [[ "$r" == "y" ]] || die "user abort"
}

# ── Platform-aware install hints ─────────────────────────────────────────────
install_hint() {
    local tool="$1"
    local os
    os="$(uname -s)"
    case "$tool" in
        gh)
            case "$os" in
                Darwin) echo "Install with:  brew install gh" ;;
                Linux)  echo "Install with:  sudo apt install gh  OR  sudo dnf install gh" ;;
                *)      echo "See: https://cli.github.com/" ;;
            esac
            ;;
        gpg)
            case "$os" in
                Darwin) echo "Install with:  brew install gnupg" ;;
                Linux)  echo "Install with:  sudo apt install gnupg" ;;
                *)      echo "See: https://gnupg.org/download/" ;;
            esac
            ;;
        unix2dos)
            case "$os" in
                Darwin) echo "Install with:  brew install dos2unix" ;;
                Linux)  echo "Install with:  sudo apt install dos2unix" ;;
                *)      echo "Search your package manager for dos2unix" ;;
            esac
            ;;
        python3)
            case "$os" in
                Darwin) echo "Install with:  brew install python3" ;;
                Linux)  echo "Install with:  sudo apt install python3" ;;
                *)      echo "See: https://www.python.org/downloads/" ;;
            esac
            ;;
    esac
}

# ── Prerequisite checks ─────────────────────────────────────────────────────
check_prereqs() {
    section "Prerequisites"

    local missing=()

    # Always needed for build/draft/publish
    if [[ "$MODE" != "refresh-openssl" ]]; then
        for cmd in git sed tar zip; do
            if ! command -v "$cmd" &>/dev/null; then
                missing+=("$cmd")
            fi
        done
    fi

    # GPG: required for --sign and --draft, optional otherwise
    if [[ "$SKIP_SIGN" == false ]]; then
        if ! command -v gpg &>/dev/null; then
            err "gpg is required for signing. $(install_hint gpg)"
            missing+=("gpg")
        fi
    fi

    # Windows build optional tools
    if [[ "$SKIP_WIN" == false && "$MODE" == "build" || "$MODE" == "draft" ]]; then
        if ! command -v python3 &>/dev/null; then
            warn "python3 not found — Windows HTML doc conversion will be skipped"
            warn "$(install_hint python3)"
        elif ! python3 -c "import markdown" &>/dev/null; then
            warn "python3 markdown module not found — install with: pip3 install markdown"
        fi
        if ! command -v unix2dos &>/dev/null; then
            warn "unix2dos not found — Windows line-ending conversion will be skipped"
            warn "$(install_hint unix2dos)"
        fi
    fi

    # gh: required for --draft and --publish
    if [[ "$MODE" == "draft" || "$MODE" == "publish" ]]; then
        if ! command -v gh &>/dev/null; then
            err "GitHub CLI (gh) is required for --${MODE}."
            err "$(install_hint gh)"
            missing+=("gh")
        else
            # Verify gh is authenticated
            if ! gh auth status &>/dev/null; then
                err "GitHub CLI is not authenticated. Run: gh auth login"
                missing+=("gh-auth")
            fi
        fi
    fi

    # refresh-openssl just needs unzip
    if [[ "$MODE" == "refresh-openssl" ]]; then
        if ! command -v unzip &>/dev/null; then
            missing+=("unzip")
        fi
    fi

    if (( ${#missing[@]} > 0 )); then
        die "Missing required tools: ${missing[*]}"
    fi

    ok "Required tools present"

    # Show tool versions for reproducibility
    if command -v git &>/dev/null; then
        info "git  $(git --version | awk '{print $3}')"
    fi
    if [[ "$SKIP_SIGN" == false ]] && command -v gpg &>/dev/null; then
        info "gpg  $(gpg --version | head -n 1)"
    fi
    if [[ "$MODE" == "draft" || "$MODE" == "publish" ]] && command -v gh &>/dev/null; then
        info "gh   $(gh --version | head -n 1 | awk '{print $3}')"
    fi
}

# ── Git state checks ────────────────────────────────────────────────────────
check_git_state() {
    if [[ ! -d .git ]]; then
        die "Not a git repository. Run from the easy-rsa repo root."
    fi

    # Only check dirty state when building from local tree;
    # fresh-clone builds compare trees separately in prepare_source_tree()
    if [[ "$USE_LOCAL" == true ]]; then
        if ! git diff --quiet HEAD 2>/dev/null; then
            if [[ "$MODE" == "draft" && "$FORCE" != true ]]; then
                die "Working tree has uncommitted changes. Commit or stash first, or use --force."
            else
                warn "Working tree has uncommitted changes"
            fi
        fi

        local untracked
        untracked=$(git ls-files --others --exclude-standard -- easyrsa3/ doc/ ChangeLog 2>/dev/null)
        if [[ -n "$untracked" ]]; then
            warn "Untracked files in source directories:"
            while IFS= read -r f; do
                warn "  $f"
            done <<< "$untracked"
        fi
    fi
}

# ── Source tree preparation ──────────────────────────────────────────────────
_compare_trees() {
    local clean_dir="$1"

    # Diff the tracked source directories that get staged into builds
    local diff_output
    diff_output=$(diff -rq \
        --exclude='.git' \
        --exclude='build' \
        --exclude='dist-staging*' \
        --exclude='.github' \
        "$REPO_ROOT" "$clean_dir" 2>/dev/null || true)

    if [[ -n "$diff_output" ]]; then
        warn "Local tree differs from origin"
        # Full diff goes to build log only
        _log "[DIFF] Local vs origin:"
        while IFS= read -r line; do
            _log "  $line"
        done <<< "$diff_output"
    else
        ok "Local tree matches origin"
    fi
}

prepare_source_tree() {
    section "Source Tree"

    if [[ "$USE_LOCAL" == true ]]; then
        SRC_ROOT="."
        info "Using local working tree"
        return
    fi

    local origin_url
    origin_url=$(git remote get-url origin 2>/dev/null) \
        || die "No 'origin' remote configured"

    # Clone a clean copy from origin
    local tmpdir
    tmpdir=$(mktemp -d)
    CLONE_DIR="$tmpdir"

    info "Cloning from origin..."
    git clone --depth=1 "$origin_url" "$tmpdir" &>/dev/null \
        || die "git clone failed"
    ok "Clean source tree ready"

    SRC_ROOT="$tmpdir"

    # Compare local tree against the fresh clone
    _compare_trees "$tmpdir"
}

# ── Version detection ────────────────────────────────────────────────────────
# Parse a version string "M.m.p" into components
parse_version() {
    local ver="$1"
    VER_MAJOR="${ver%%.*}"
    local rest="${ver#*.}"
    VER_MINOR="${rest%%.*}"
    VER_PATCH="${rest#*.}"
}

# Get the latest release tag (strips leading 'v')
get_latest_tag_version() {
    local tag
    tag=$(git tag --sort=-version:refname --list 'v[0-9]*' | head -n 1)
    if [[ -z "$tag" ]]; then
        echo ""
        return
    fi
    echo "${tag#v}"
}

# Get the first (most recent) version from the ChangeLog that has no git tag
get_changelog_unreleased() {
    # Match lines like "3.2.7 (2026-09-19)" or "3.2.7" at start of line
    while IFS= read -r line; do
        if [[ "$line" =~ ^([0-9]+\.[0-9]+\.[0-9]+) ]]; then
            local cl_ver="${BASH_REMATCH[1]}"
            if ! git rev-parse "v${cl_ver}" &>/dev/null; then
                echo "$cl_ver"
                return
            fi
            # First tagged version = everything above was unreleased; stop
            return
        fi
    done < ChangeLog
}

bump_version() {
    local base="$1" level="${2:-patch}"
    parse_version "$base"
    case "$level" in
        major) echo "$(( VER_MAJOR + 1 )).0.0" ;;
        minor) echo "${VER_MAJOR}.$(( VER_MINOR + 1 )).0" ;;
        patch) echo "${VER_MAJOR}.${VER_MINOR}.$(( VER_PATCH + 1 ))" ;;
        *)     die "Invalid bump level: $level (use major, minor, or patch)" ;;
    esac
}

auto_detect_version() {
    section "Version Detection"

    if [[ -n "$VERSION" ]]; then
        info "Explicit version: ${BOLD}${VERSION}${RESET}"
    else
        local latest_tag unreleased
        latest_tag=$(get_latest_tag_version)
        [[ -z "$latest_tag" ]] && die "No version tags found and no --version specified"

        info "Latest tag: ${BOLD}v${latest_tag}${RESET}"
        local commits_since
        commits_since=$(git rev-list "v${latest_tag}"..HEAD --count 2>/dev/null || echo "?")
        info "Commits since tag: ${commits_since}"

        # Strategy 1: Check ChangeLog for an unreleased version
        unreleased=$(get_changelog_unreleased)
        if [[ -n "$unreleased" && -z "$BUMP" ]]; then
            VERSION="$unreleased"
            info "Detected from ChangeLog: ${BOLD}${VERSION}${RESET} (no matching tag)"
        # Strategy 2: Use the latest tag version when HEAD is at the tag or
        # when building a draft (additional commits are fixes for the same release)
        elif [[ ( "$commits_since" == "0" || "$MODE" == "draft" ) && -z "$BUMP" ]]; then
            VERSION="$latest_tag"
            info "Using tag version: ${BOLD}v${VERSION}${RESET} (${commits_since} commits since tag)"
        # Strategy 3: Bump from latest tag
        else
            local level="${BUMP:-patch}"
            VERSION=$(bump_version "$latest_tag" "$level")
            info "Bumped ${level} from ${latest_tag}: ${BOLD}${VERSION}${RESET}"
        fi
    fi

    # Append version to DIST_ROOT for per-version isolation
    DIST_ROOT="${DIST_ROOT}-${VERSION}"
    info "Dist root: ${BOLD}${DIST_ROOT}${RESET}"
}

# ── Dist clean ───────────────────────────────────────────────────────────────
dist_clean() {
    section "Preparing Build Directory"

    if [[ -e "$DIST_ROOT" ]]; then
        if [[ -n "$DISTCLEAN" ]]; then
            rm -rf "$DIST_ROOT" || die "dist_clean failed to rm"
            ok "Removed ${DIST_ROOT}"
        else
            # Incremental: clean staging subdirs and old artifacts;
            # build logs (timestamped) accumulate
            rm -rf "$DIST_ROOT/unix" "$DIST_ROOT/win32" "$DIST_ROOT/win64"
            ok "Cleaned staging directories in ${DIST_ROOT}"

            # Remove old archives, signatures, and checksums
            local old_artifacts=()
            local f
            for f in "$DIST_ROOT"/*.tgz "$DIST_ROOT"/*.zip "$DIST_ROOT"/*.log "$DIST_ROOT"/*.sig "$DIST_ROOT"/*.sha256; do
                [[ -e "$f" ]] && old_artifacts+=("$f")
            done
            if (( ${#old_artifacts[@]} > 0 )); then
                for f in "${old_artifacts[@]}"; do
                    rm -f "$f"
                    info "Removed $(basename "$f")"
                done
                ok "Cleaned ${#old_artifacts[@]} old artifact(s)"
            fi
        fi
    fi

    if [[ -d "easyrsa3/pki" ]]; then
        warn "Found test pki directory, removing..."
        rm -rf easyrsa3/pki
    fi

    mkdir -p "$DIST_ROOT" || die "dist_clean failed to mkdir"
    ok "Created ${DIST_ROOT}/"
}

# ── Stage Unix ───────────────────────────────────────────────────────────────
stage_unix() {
    section "Staging Unix"

    local pv="$PRODUCT-$VERSION"
    mkdir -p "$DIST_ROOT/unix/$pv"

    local src_files="easyrsa3/. Licensing/. COPYING.md ChangeLog README.md README.quickstart.md doc"
    local f
    for f in $src_files; do
        cp -R "$SRC_ROOT/$f" "$DIST_ROOT/unix/$pv/" || die "failed to copy $f"
    done
    ok "Copied source files"

    # Stamp version info into the easyrsa script
    local head_hash
    head_hash=$(git rev-parse HEAD)
    # FreeBSD does not accept -i without argument in a way also acceptable by GNU sed
    sed -i.tmp -e "s/~VER~/$VERSION/" \
               -e "s|~DATE~|$(date)|" \
               -e "s/~HOST~/$(hostname -s)/" \
               -e "s/~GITHEAD~/$head_hash/" \
               "$DIST_ROOT/unix/$pv/easyrsa" || die "Cannot update easyrsa version data"
    rm -f "$DIST_ROOT/unix/$pv/easyrsa.tmp"
    ok "Stamped version ${VERSION} into easyrsa"

    # Exclude files not shipped
    rm -rf "$DIST_ROOT/unix/$pv/doc/TODO" || die "failed rm TODO"

    info "Staged: ${DIM}${DIST_ROOT}/unix/${pv}/${RESET}"
}

# ── Stage Windows ────────────────────────────────────────────────────────────
stage_win() {
    section "Staging Windows"

    local pv="$PRODUCT-$VERSION"
    local win head_hash
    head_hash=$(git rev-parse HEAD)

    for win in win32 win64; do
        info "Building ${BOLD}${win}${RESET} distribution..."

        mkdir -p "$DIST_ROOT/$win/$pv"
        mkdir -p "$DIST_ROOT/$win/$pv/doc"

        # Convert markdown docs to HTML (working on temp copies, not source tree)
        local f
        for f in doc/*.md README.md README.quickstart.md COPYING.md; do
            local tmp_md
            tmp_md=$(mktemp)
            sed -e "s/~~~/$VERSION/" "$SRC_ROOT/$f" > "$tmp_md"
            if command -v python3 &>/dev/null && python3 -c "import markdown" &>/dev/null; then
                python3 -m markdown "$tmp_md" \
                    > "$DIST_ROOT/$win/$pv/${f%.md}.html" \
                    || die "Failed to convert $f to HTML"
            else
                # Fallback: copy the markdown with version substituted
                cp "$tmp_md" "$DIST_ROOT/$win/$pv/$f"
            fi
            rm -f "$tmp_md"
        done

        # Copy core files
        local src_files="easyrsa3/. ChangeLog COPYING.md Licensing distro/windows/Licensing distro/windows/bin"
        for f in $src_files; do
            cp -R "$SRC_ROOT/$f" "$DIST_ROOT/$win/$pv/" || die "failed to copy $f"
        done

        # Copy arch-specific OpenSSL binaries
        local ossl_found=false
        for f in "$SRC_ROOT/distro/windows/$win"/lib* "$SRC_ROOT/distro/windows/$win/openssl.exe"; do
            if [[ -e "$f" ]]; then
                cp -R "$f" "$DIST_ROOT/$win/$pv/" || die "failed to copy $f"
                ossl_found=true
            fi
        done
        if [[ "$ossl_found" == false ]]; then
            warn "No OpenSSL binaries found in distro/windows/$win/"
            warn "Run with --refresh-openssl to update them"
        fi

        # Copy Windows-specific files with line-ending conversion
        local wf
        for wf in README-Windows.txt EasyRSA-Start.bat; do
            cp -R "$SRC_ROOT/distro/windows/$wf" "$DIST_ROOT/$win/$pv/" \
                || die "failed to copy $wf"
            if command -v unix2dos &>/dev/null; then
                unix2dos "$DIST_ROOT/$win/$pv/$wf" 2>/dev/null \
                    || die "unix2dos conversion failed for $wf"
            fi
        done

        # Stamp version
        sed -i.tmp -e "s/~VER~/$VERSION/" \
                   -e "s|~DATE~|$(date)|" \
                   -e "s/~HOST~/$(hostname -s)/" \
                   -e "s/~GITHEAD~/$head_hash/" \
                   "$DIST_ROOT/$win/$pv/easyrsa" || die "Cannot update easyrsa version data"
        rm -f "$DIST_ROOT/$win/$pv/easyrsa.tmp"

        # Exclude files not shipped
        rm -rf "$DIST_ROOT/$win/$pv/doc/TODO" || die "failed rm TODO"

        ok "Staged ${win}"
    done

    info "Staged: ${DIM}${DIST_ROOT}/{win32,win64}/${pv}/${RESET}"
}

# ── GPG sign and verify ─────────────────────────────────────────────────────
sign_verify() {
    local file="$1"

    if ! command -v gpg &>/dev/null; then
        warn "gpg not found — skipping signature for $(basename "$file")"
        return 1
    fi

    if [[ ! -f "$file" ]]; then
        warn "File not found for signing: $file"
        return 1
    fi

    info "Signing $(basename "$file")..."
    if ! gpg -qb "$file" 2>/dev/null; then
        warn "GPG signing failed for $(basename "$file")"
        return 1
    fi

    if ! gpg -q --verify "${file}.sig" 2>/dev/null; then
        warn "GPG verification failed for $(basename "$file")"
        return 1
    fi

    ok "Signed and verified: $(basename "$file")"
}

# ── Generate SHA256 checksums ────────────────────────────────────────────────
generate_checksums() {
    local dir="$1"
    section "Checksums"

    local checksum_file="${dir}/${PRODUCT}-${VERSION}.sha256"
    local shabin

    if command -v sha256sum &>/dev/null; then
        shabin="sha256sum"
    elif command -v shasum &>/dev/null; then
        shabin="shasum -a 256"
    else
        warn "No sha256sum or shasum found — skipping checksums"
        return
    fi

    (
        cd "$dir"
        local f
        for f in *.tgz *.zip; do
            [[ -e "$f" ]] || continue
            $shabin "$f"
        done
    ) > "$checksum_file"

    ok "Checksums written to $(basename "$checksum_file")"
    while IFS= read -r line; do
        printf '       %s\n' "$line"
    done < "$checksum_file"
}

# ── Create archives ─────────────────────────────────────────────────────────
make_tar() {
    local pv="$PRODUCT-$VERSION"
    info "Creating Unix tarball..."

    (cd "$DIST_ROOT/unix/" && tar -czf "../${pv}.tgz" "$pv") \
        || die "tar failed"
    ok "Created ${DIST_ROOT}/${pv}.tgz"

    if [[ "$SKIP_SIGN" == false ]]; then
        sign_verify "$DIST_ROOT/${pv}.tgz"
    fi
}

make_zip() {
    local pv="$PRODUCT-$VERSION"

    local win
    for win in win32 win64; do
        info "Creating ${win} zip..."

        (cd "$DIST_ROOT/$win/" && zip -qr "../${pv}-${win}.zip" "$pv") \
            || die "zip failed for $win"
        ok "Created ${DIST_ROOT}/${pv}-${win}.zip"

        if [[ "$SKIP_SIGN" == false ]]; then
            sign_verify "$DIST_ROOT/${pv}-${win}.zip"
        fi
    done
}

# ── ChangeLog management ────────────────────────────────────────────────────
changelog_has_version() {
    grep -qE "^${VERSION//./\\.}( |$)" ChangeLog
}

update_changelog_date() {
    section "ChangeLog"

    local today
    today=$(date +%Y-%m-%d)

    if ! changelog_has_version; then
        # Insert a new version header after the title line
        info "Adding new entry for ${VERSION} to ChangeLog"
        local tmpfile
        tmpfile=$(mktemp)
        local inserted=false
        while IFS= read -r cl_line || [[ -n "$cl_line" ]]; do
            printf '%s\n' "$cl_line"
            if [[ "$inserted" == false && "$cl_line" == "Easy-RSA 3 ChangeLog"* ]]; then
                printf '\n%s (%s)\n\n   * (pending release notes)\n' \
                    "$VERSION" "$today"
                inserted=true
            fi
        done < ChangeLog > "$tmpfile"
        mv "$tmpfile" ChangeLog
        ok "Added ${VERSION} (${today}) header to ChangeLog"
    else
        # Update or add the date on the existing header
        local existing_line
        existing_line=$(grep -E "^${VERSION//./\\.}" ChangeLog | head -n 1)

        if [[ "$existing_line" =~ \(.*\) ]]; then
            # Has a date already — update it
            local old_date="${BASH_REMATCH[0]}"
            if [[ "$old_date" == "(${today})" ]]; then
                ok "ChangeLog already has ${VERSION} (${today})"
            else
                sed -i.tmp -e "s/^${VERSION//./\\.} ${old_date//\//\\/}/${VERSION} (${today})/" ChangeLog
                rm -f ChangeLog.tmp
                ok "Updated ChangeLog date: ${old_date} → (${today})"
            fi
        else
            # Has version but no date — add it
            sed -i.tmp -e "s/^${VERSION//./\\.}$/${VERSION} (${today})/" ChangeLog
            rm -f ChangeLog.tmp
            ok "Added date to ChangeLog: ${VERSION} (${today})"
        fi
    fi
}

# ── Extract release notes from ChangeLog ─────────────────────────────────────
get_release_notes() {
    local ver="$1"
    local in_section=false
    local notes=""

    while IFS= read -r line; do
        if [[ "$line" =~ ^${ver//./\\.} ]]; then
            in_section=true
            continue
        fi
        # Next version header = end of section
        if $in_section && [[ "$line" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
            break
        fi
        if $in_section; then
            notes+="${line}"$'\n'
        fi
    done < ChangeLog

    # Trim leading/trailing blank lines (portable across GNU and BSD)
    echo "$notes" | awk '
        /[^ \t]/ { found=1 }
        found { lines[++n]=$0 }
        END { for (i=n; i>=1; i--) if (lines[i] ~ /[^ \t]/) { last=i; break }
              for (i=1; i<=last; i++) print lines[i] }'
}

# ── Get the tag immediately before the given one (for release-note ranges) ──
get_previous_tag() {
    local current_tag="$1"
    # List version tags sorted descending; return the first one after current_tag
    local found=false
    local tag
    while IFS= read -r tag; do
        if $found; then
            echo "$tag"
            return
        fi
        [[ "$tag" == "$current_tag" ]] && found=true
    done < <(git tag --sort=-version:refname --list 'v[0-9]*')
    # Tag not in list (doesn't exist yet) — latest existing tag is the previous
    if ! $found; then
        git tag --sort=-version:refname --list 'v[0-9]*' | head -n 1
    fi
}

# ── Build combined release notes (ChangeLog + GitHub auto-generated) ────────
build_release_notes() {
    local tag="$1"
    local prev_tag
    prev_tag=$(get_previous_tag "$tag")

    # ChangeLog section
    local cl_notes
    cl_notes=$(get_release_notes "$VERSION")

    # GitHub auto-generated notes (commit list, new contributors, etc.)
    local api_args=(-f "tag_name=$tag")
    # If the tag doesn't exist on the remote yet, tell the API what commit to target
    if ! git ls-remote --tags origin "$tag" 2>/dev/null | grep -q .; then
        api_args+=(-f "target_commitish=$(git rev-parse HEAD)")
    fi
    [[ -n "$prev_tag" ]] && api_args+=(-f "previous_tag_name=$prev_tag")

    local gh_notes=""
    gh_notes=$(gh api repos/{owner}/{repo}/releases/generate-notes \
        "${api_args[@]}" --jq .body 2>/dev/null || true)

    # Combine: ChangeLog first, then GitHub auto-generated
    local combined=""
    if [[ -n "$cl_notes" ]]; then
        combined+="## ChangeLog"$'\n\n'"${cl_notes}"
    fi
    if [[ -n "$gh_notes" ]]; then
        [[ -n "$combined" ]] && combined+=$'\n'
        combined+="${gh_notes}"
    fi

    echo "$combined"
}

# ── Collect release assets ────────────────────────────────────────────────────
# Populates the global RELEASE_ASSETS array with files to upload:
# archives (.tgz, .zip), build log (.log), and GPG signatures (.sig) for each.
collect_release_assets() {
    RELEASE_ASSETS=()
    local f

    # Archives
    for f in "$DIST_ROOT"/*.tgz "$DIST_ROOT"/*.zip; do
        [[ -e "$f" ]] && RELEASE_ASSETS+=("$f")
    done

    # Only the latest build log (by modification time), plus its .sig
    local latest_log
    latest_log=$(ls -t "$DIST_ROOT"/*.log 2>/dev/null | head -n 1)
    if [[ -n "$latest_log" ]]; then
        RELEASE_ASSETS+=("$latest_log")
        [[ -e "${latest_log}.sig" ]] && RELEASE_ASSETS+=("${latest_log}.sig")
    fi

    # Signatures for archives (.tgz.sig, .zip.sig)
    for f in "$DIST_ROOT"/*.tgz.sig "$DIST_ROOT"/*.zip.sig; do
        [[ -e "$f" ]] && RELEASE_ASSETS+=("$f")
    done
}

# ── Delete all assets from a GitHub release ──────────────────────────────────
# Ensures stale artifacts from prior runs don't linger after re-upload.
delete_release_assets() {
    local tag="$1"
    local names
    names=$(gh release view "$tag" --json assets -q '.assets[].name' 2>/dev/null) || return 0
    if [[ -z "$names" ]]; then
        return 0
    fi
    info "Removing old assets from ${tag}..."
    local name
    while IFS= read -r name; do
        gh release delete-asset "$tag" "$name" --yes 2>/dev/null \
            && _log "Deleted asset: $name"
    done <<< "$names"
    ok "Old assets removed"
}

# ── GitHub draft release ─────────────────────────────────────────────────────
create_draft_release() {
    section "GitHub Draft Release"

    local tag="v${VERSION}"

    # Update ChangeLog and commit
    update_changelog_date

    if ! git diff --quiet ChangeLog 2>/dev/null; then
        info "Committing ChangeLog update..."
        git add ChangeLog
        git commit -m "Update ChangeLog for release ${VERSION}" \
            || die "git commit failed"
        ok "Committed ChangeLog"
    fi

    # Push commits (no tag — tag is created by GitHub at publish time)
    info "Pushing to origin..."
    git push origin HEAD \
        || die "git push failed"
    ok "Pushed to origin"

    # Collect release assets (archives, log, signatures)
    collect_release_assets

    if (( ${#RELEASE_ASSETS[@]} == 0 )); then
        warn "No dist artifacts found to attach"
    else
        info "Release assets to upload:"
        local f
        for f in "${RELEASE_ASSETS[@]}"; do
            printf '       %s\n' "$(basename "$f")"
        done
    fi

    # Build combined release notes (ChangeLog + GitHub auto-generated)
    info "Generating release notes..."
    local notes
    notes=$(build_release_notes "$tag")

    # Check if a release already exists for this tag
    local existing_release=""
    local is_draft=""
    if gh release view "$tag" &>/dev/null; then
        existing_release=true
        is_draft=$(gh release view "$tag" --json isDraft -q .isDraft 2>/dev/null)
    fi

    if [[ "$existing_release" == true ]]; then
        if [[ "$is_draft" != "true" ]]; then
            warn "Release ${tag} exists and is published (not a draft)"
            confirm "Overwrite published release ${tag}?" ""
        else
            info "Existing draft release found for ${tag} — updating"
        fi

        # Update title, notes, and target commit on the existing release
        gh release edit "$tag" \
            --title "${VERSION}" \
            --notes "$notes" \
            --target "$(git rev-parse HEAD)" \
            || die "gh release edit failed"
        ok "Updated release notes and metadata for ${tag}"

        # Remove old assets then upload fresh set
        delete_release_assets "$tag"
        if (( ${#RELEASE_ASSETS[@]} > 0 )); then
            gh release upload "$tag" "${RELEASE_ASSETS[@]}" \
                || die "gh release upload failed"
            ok "Uploaded ${#RELEASE_ASSETS[@]} assets to ${tag}"
        fi
    else
        info "Creating draft pre-release on GitHub..."

        # Build the gh command arguments
        # --target tells GitHub where to create the tag at publish time
        local gh_args=(
            gh release create "$tag"
            --draft
            --prerelease
            --target "$(git rev-parse HEAD)"
            --title "${VERSION}"
            --notes "$notes"
        )

        # Append each asset
        for f in "${RELEASE_ASSETS[@]}"; do
            gh_args+=("$f")
        done

        if "${gh_args[@]}"; then
            ok "Draft pre-release created: ${tag}"
        else
            die "gh release create failed"
        fi
    fi

    local url
    url=$(gh release view "$tag" --json url -q .url 2>/dev/null || echo "")
    if [[ -n "$url" ]]; then
        info "Review at: ${BOLD}${url}${RESET}"
    fi
}

# ── Publish release ──────────────────────────────────────────────────────────
publish_release() {
    section "Publish GitHub Release"

    local tag="v${VERSION}"

    # Verify the release exists
    if ! gh release view "$tag" &>/dev/null; then
        die "No release found for ${tag}. Create one first with --draft."
    fi

    local is_draft
    is_draft=$(gh release view "$tag" --json isDraft -q .isDraft 2>/dev/null)
    if [[ "$is_draft" != "true" ]]; then
        warn "Release ${tag} is not a draft — it may already be published"
        confirm "Proceed anyway?" ""
    fi

    # Regenerate release notes (picks up latest ChangeLog + commits)
    info "Regenerating release notes..."
    local notes
    notes=$(build_release_notes "$tag")

    gh release edit "$tag" \
        --title "${VERSION}" \
        --notes "$notes" \
        --target "$(git rev-parse HEAD)" \
        || die "gh release edit failed"
    ok "Updated release notes and target"

    # Show what's attached before publishing
    info "Release assets:"
    gh release view "$tag" --json assets -q '.assets[].name' 2>/dev/null | while IFS= read -r name; do
        printf '       %s\n' "$name"
    done

    confirm "Publish release ${tag}?" ""

    info "Publishing release ${BOLD}${tag}${RESET}..."
    gh release edit "$tag" --draft=false --prerelease=false \
        || die "gh release edit failed"

    ok "Release ${tag} is now published"

    # Fetch the tag that GitHub just created
    info "Fetching new tag from origin..."
    git fetch origin tag "$tag" 2>/dev/null \
        || warn "Could not fetch tag ${tag} — run: git fetch --tags origin"

    local url
    url=$(gh release view "$tag" --json url -q .url 2>/dev/null || echo "")
    if [[ -n "$url" ]]; then
        info "URL: ${BOLD}${url}${RESET}"
    fi
}

# ── Verify existing artifacts ────────────────────────────────────────────────
verify_artifacts() {
    section "Verifying Artifacts"

    local pv="$PRODUCT-$VERSION"
    local pass=0
    local fail=0

    # Determine which archives to expect
    local expected_archives=()
    if [[ "$SKIP_UNIX" == false ]]; then
        expected_archives+=("${DIST_ROOT}/${pv}.tgz")
    fi
    if [[ "$SKIP_WIN" == false ]]; then
        expected_archives+=("${DIST_ROOT}/${pv}-win32.zip")
        expected_archives+=("${DIST_ROOT}/${pv}-win64.zip")
    fi

    # 1. Check archives exist
    info "Checking archives..."
    local f
    for f in "${expected_archives[@]}"; do
        if [[ -f "$f" ]]; then
            ok "Found $(basename "$f")"
            (( pass++ ))
        else
            err "Missing $(basename "$f")"
            (( fail++ ))
        fi
    done

    # 2. Verify GPG signatures
    info "Checking GPG signatures..."
    if ! command -v gpg &>/dev/null; then
        warn "gpg not found — skipping signature verification"
    else
        for f in "${expected_archives[@]}"; do
            local sig="${f}.sig"
            if [[ ! -f "$sig" ]]; then
                warn "No signature file: $(basename "$sig")"
                (( fail++ ))
                continue
            fi
            if [[ ! -f "$f" ]]; then
                continue  # already reported missing above
            fi
            if gpg -q --verify "$sig" 2>/dev/null; then
                ok "GPG valid: $(basename "$sig")"
                (( pass++ ))
            else
                err "GPG INVALID: $(basename "$sig")"
                (( fail++ ))
            fi
        done
    fi

    # 3. Verify SHA256 checksums
    info "Checking SHA256 checksums..."
    local checksum_file="${DIST_ROOT}/${pv}.sha256"
    if [[ ! -f "$checksum_file" ]]; then
        warn "No checksum file found: $(basename "$checksum_file")"
        (( fail++ ))
    else
        local shabin=""
        if command -v sha256sum &>/dev/null; then
            shabin="sha256sum"
        elif command -v shasum &>/dev/null; then
            shabin="shasum -a 256"
        fi

        if [[ -z "$shabin" ]]; then
            warn "No sha256sum or shasum found — skipping checksum verification"
        else
            # Verify each line in the checksum file
            while IFS= read -r line; do
                local expected_hash file_name
                expected_hash=$(echo "$line" | awk '{print $1}')
                file_name=$(echo "$line" | awk '{print $2}')
                # Strip any leading * or ./ from filename
                file_name="${file_name#\*}"
                file_name="${file_name#./}"

                local full_path="${DIST_ROOT}/${file_name}"
                if [[ ! -f "$full_path" ]]; then
                    warn "Checksum entry for missing file: $file_name"
                    (( fail++ ))
                    continue
                fi

                local actual_hash
                actual_hash=$($shabin "$full_path" | awk '{print $1}')
                if [[ "$actual_hash" == "$expected_hash" ]]; then
                    ok "SHA256 match: $file_name"
                    (( pass++ ))
                else
                    err "SHA256 MISMATCH: $file_name"
                    err "  expected: $expected_hash"
                    err "  actual:   $actual_hash"
                    (( fail++ ))
                fi
            done < "$checksum_file"
        fi
    fi

    # Summary
    section "Verification Summary"
    printf '  %sPassed: %d%s\n' "$GREEN" "$pass" "$RESET"
    if (( fail > 0 )); then
        printf '  %sFailed: %d%s\n' "$RED" "$fail" "$RESET"
        die "Verification failed"
    else
        printf '  %sFailed: %d%s\n' "$DIM" "$fail" "$RESET"
        ok "All checks passed"
    fi
}

# ── Refresh OpenSSL Windows binaries ─────────────────────────────────────────
refresh_openssl() {
    section "Refresh OpenSSL Binaries"

    local zip_path="$OPENSSL_ZIP"

    # Auto-find the latest openssl zip if not specified
    if [[ -z "$zip_path" ]]; then
        info "Searching for OpenSSL builds in \$HOME..."
        # Look for openssl-*.zip files, sorted newest first
        zip_path=$(ls -t "$HOME"/openssl-*.zip 2>/dev/null | head -n 1 || true)
        if [[ -z "$zip_path" ]]; then
            err "No openssl-*.zip found in $HOME"
            err "Build OpenSSL with:  ~/ersa-home/build_openssl_v2.sh"
            err "Or specify a path:   --refresh-openssl=/path/to/openssl-3.x.x.zip"
            die "No OpenSSL zip available"
        fi
        info "Auto-detected: ${BOLD}${zip_path}${RESET}"
    fi

    if [[ ! -f "$zip_path" ]]; then
        die "File not found: $zip_path"
    fi

    # Show zip contents
    info "Archive contents:"
    unzip -l "$zip_path" | tail -n +4 | sed '$d' | sed '$d' | while IFS= read -r line; do
        printf '       %s\n' "$line"
    done

    confirm "Extract and update distro/windows/ ?" ""

    # Extract to temp directory
    local tmpdir
    tmpdir=$(mktemp -d)
    trap "rm -rf '$tmpdir'" RETURN
    unzip -qo "$zip_path" -d "$tmpdir"

    # Update win32
    local arch
    for arch in win32 win64; do
        local src_dir="$tmpdir/$arch"
        local dst_dir="distro/windows/$arch"

        if [[ ! -d "$src_dir" ]]; then
            warn "No $arch directory in zip — skipping"
            continue
        fi

        mkdir -p "$dst_dir"
        local count=0
        local f
        for f in "$src_dir"/*; do
            [[ -f "$f" ]] || continue
            cp "$f" "$dst_dir/"
            (( count++ ))
        done
        ok "Updated ${dst_dir}/ (${count} files)"
    done

    # Show what we have now
    section "Current OpenSSL Binaries"
    for arch in win32 win64; do
        local exe="distro/windows/$arch/openssl.exe"
        if [[ -f "$exe" ]]; then
            local size
            if stat --version &>/dev/null; then
                size=$(stat -c%s "$exe")
            else
                size=$(stat -f%z "$exe")
            fi
            info "$arch/openssl.exe  ($(awk -v s="$size" 'BEGIN { printf "%.1fM", s/1048576 }'))"
        else
            warn "$arch/openssl.exe  NOT FOUND"
        fi

        # List DLLs
        for dll in "distro/windows/$arch"/lib*.dll; do
            [[ -f "$dll" ]] || continue
            info "$arch/$(basename "$dll")"
        done
    done

    ok "OpenSSL binaries refreshed"
    info "Don't forget to commit the updated binaries before building a release"
}

# ── Build summary ────────────────────────────────────────────────────────────
build_summary() {
    section "Build Summary"

    local pv="$PRODUCT-$VERSION"
    printf '  %-20s %s\n' "Product:"  "$PRODUCT"
    printf '  %-20s %s\n' "Version:"  "$VERSION"
    printf '  %-20s %s\n' "Git HEAD:" "$(git rev-parse --short HEAD)"
    printf '  %-20s %s\n' "Dist root:" "$DIST_ROOT"

    if [[ "$SKIP_UNIX" == false ]]; then
        printf '  %-20s %s\n' "Unix tarball:" "${DIST_ROOT}/${pv}.tgz"
    fi
    if [[ "$SKIP_WIN" == false ]]; then
        printf '  %-20s %s\n' "Win32 zip:" "${DIST_ROOT}/${pv}-win32.zip"
        printf '  %-20s %s\n' "Win64 zip:" "${DIST_ROOT}/${pv}-win64.zip"
    fi
    if [[ "$SKIP_SIGN" == false ]]; then
        printf '  %-20s %s\n' "Signed:" "yes (GPG + SHA256)"
    fi

    # List all produced files with sizes
    printf '\n  %s\n' "Artifacts:"
    local f
    for f in "$DIST_ROOT"/*.tgz "$DIST_ROOT"/*.zip "$DIST_ROOT"/*.log "$DIST_ROOT"/*.sig "$DIST_ROOT"/*.sha256; do
        [[ -e "$f" ]] || continue
        local size
        if stat --version &>/dev/null; then
            size=$(stat -c%s "$f")  # GNU
        else
            size=$(stat -f%z "$f")  # BSD/macOS
        fi
        # Human-readable size
        local human
        if (( size > 1048576 )); then
            human=$(awk -v s="$size" 'BEGIN { printf "%.1fM", s/1048576 }')
        elif (( size > 1024 )); then
            human=$(awk -v s="$size" 'BEGIN { printf "%.1fK", s/1024 }')
        else
            human="${size}B"
        fi
        printf '    %-40s %s\n' "$(basename "$f")" "$human"
    done

    printf '  %-20s %s\n' "Total time:" "$(elapsed "$SCRIPT_START")"
}

# ── Dry-run wrapper ──────────────────────────────────────────────────────────
run_build() {
    if [[ "$DRY_RUN" == true ]]; then
        section "Dry Run — would perform these steps"
        if [[ "$USE_LOCAL" == true ]]; then
            info "Source: local working tree"
        else
            info "Source: fresh clone from origin"
        fi
        info "Dist root: ${DIST_ROOT}"
        [[ "$SKIP_UNIX" == false ]] && info "Stage Unix distribution"
        [[ "$SKIP_WIN"  == false ]] && info "Stage Windows distributions (win32, win64)"
        [[ "$SKIP_TAR"  == false ]] && info "Create Unix tarball"
        [[ "$SKIP_ZIP"  == false ]] && info "Create Windows zip files"
        [[ "$SKIP_SIGN" == false ]] && info "GPG-sign all archives and generate SHA256 checksums"
        [[ "$MODE" == "draft" ]]    && info "Update ChangeLog, commit, push, create/update draft GitHub release (no tag)"
        [[ "$MODE" == "draft" ]]    && info "Upload archives + build log + .sig as release assets"
        [[ "$MODE" == "build" ]]    && info "If a draft release exists for v${VERSION}, offer to publish it"
        printf '\n%sDry run complete — no changes made.%s\n' "$DIM" "$RESET"
        return
    fi

    dist_clean

    local t_stage
    t_stage=$(date +%s)

    [[ "$SKIP_UNIX" == false ]] && stage_unix
    [[ "$SKIP_WIN"  == false ]] && stage_win

    ok "Staging complete ($(elapsed "$t_stage"))"

    local t_archive
    t_archive=$(date +%s)

    [[ "$SKIP_TAR" == false ]] && make_tar
    [[ "$SKIP_ZIP" == false ]] && make_zip

    ok "Archives complete ($(elapsed "$t_archive"))"

    # Generate checksums when we have archives
    if [[ "$SKIP_TAR" == false || "$SKIP_ZIP" == false ]]; then
        generate_checksums "$DIST_ROOT"
    fi

    # Copy a redacted build log into DIST_ROOT for release (strips private system info)
    if [[ -n "$BUILD_LOG" && -f "$BUILD_LOG" ]]; then
        sed -e '/#\[PRIVATE\]/,/#\[\/PRIVATE\]/d' \
            -e '/\[DIFF\]/d' \
            "$BUILD_LOG" > "$DIST_ROOT/$(basename "$BUILD_LOG")"
        info "Build log (redacted) copied to ${DIST_ROOT}/$(basename "$BUILD_LOG")"
        if [[ "$SKIP_SIGN" == false ]]; then
            sign_verify "$DIST_ROOT/$(basename "$BUILD_LOG")"
        fi
    fi

    if [[ "$MODE" == "draft" ]]; then
        create_draft_release
    fi

    # Plain build: if a draft release exists, offer to publish with fresh artifacts
    if [[ "$MODE" == "build" ]] && command -v gh &>/dev/null; then
        local tag="v${VERSION}"
        local is_draft=""
        is_draft=$(gh release view "$tag" --json isDraft -q .isDraft 2>/dev/null || true)
        if [[ "$is_draft" == "true" ]]; then
            section "Existing Draft Release"
            info "Draft release found for ${tag}"
            confirm "Update assets and publish ${tag}?" ""

            # Regenerate release notes
            info "Generating release notes..."
            local notes
            notes=$(build_release_notes "$tag")

            # Update notes and retarget to current HEAD
            gh release edit "$tag" \
                --title "${VERSION}" \
                --notes "$notes" \
                --target "$(git rev-parse HEAD)" \
                || die "gh release edit failed"
            ok "Updated release notes and target"

            # Remove old assets then upload fresh set
            collect_release_assets
            delete_release_assets "$tag"
            if (( ${#RELEASE_ASSETS[@]} > 0 )); then
                gh release upload "$tag" "${RELEASE_ASSETS[@]}" \
                    || die "gh release upload failed"
                ok "Uploaded ${#RELEASE_ASSETS[@]} assets"
            fi

            # Publish
            info "Publishing release ${BOLD}${tag}${RESET}..."
            gh release edit "$tag" --draft=false --prerelease=false \
                || die "gh release edit failed"
            ok "Release ${tag} is now published"

            # Fetch the tag GitHub just created
            git fetch origin tag "$tag" 2>/dev/null \
                || warn "Could not fetch tag ${tag} — run: git fetch --tags origin"

            local url
            url=$(gh release view "$tag" --json url -q .url 2>/dev/null || echo "")
            if [[ -n "$url" ]]; then
                info "URL: ${BOLD}${url}${RESET}"
            fi
        fi
    fi

    build_summary
}

# ── Main ─────────────────────────────────────────────────────────────────────
main() {
    SCRIPT_START=$(date +%s)
    trap log_footer EXIT

    section "Easy-RSA Distribution Builder"

    # --draft automatically enables signing
    if [[ "$MODE" == "draft" && "$SKIP_SIGN" == true ]]; then
        info "Enabling GPG signing (required for --draft)"
        SKIP_SIGN=false
    fi

    check_prereqs

    case "$MODE" in
        refresh-openssl)
            refresh_openssl
            ;;
        build|draft)
            check_git_state
            prepare_source_tree
            auto_detect_version
            init_logging
            run_build
            ;;
        publish)
            check_git_state
            auto_detect_version
            init_logging
            publish_release
            ;;
        verify)
            check_git_state
            auto_detect_version
            init_logging
            verify_artifacts
            ;;
    esac

    printf '\n%s  Done.%s\n\n' "$GREEN" "$RESET"
}

# ── Parse CLI options ────────────────────────────────────────────────────────
ORIG_ARGS="$*"

while [[ $# -gt 0 ]]; do
    cmd="${1%%=*}"
    val="${1#*=}"
    [[ "$1" == "$cmd" ]] && val=""
    case "$cmd" in
        --version)
            [[ -z "$val" ]] && die "empty $cmd not allowed"
            VERSION="$val"
            ;;
        --bump)
            [[ -z "$val" ]] && die "empty $cmd not allowed"
            BUMP="$val"
            ;;
        --dist-root)
            [[ -z "$val" ]] && die "empty $cmd not allowed"
            DIST_ROOT="$val"
            ;;
        --src-root)
            [[ -z "$val" ]] && die "empty $cmd not allowed"
            SRC_ROOT="$val"
            ;;
        --bin-dest)
            [[ -z "$val" ]] && die "empty $cmd not allowed"
            BIN_DEST="$val"
            ;;
        --sign)
            SKIP_SIGN=false
            ;;
        --dist-clean)
            DISTCLEAN=1
            ;;
        --no-windows)
            SKIP_WIN=true
            SKIP_ZIP=true
            ;;
        --no-unix)
            SKIP_UNIX=true
            SKIP_TAR=true
            ;;
        --no-compress)
            SKIP_ZIP=true
            SKIP_TAR=true
            ;;
        --draft)
            MODE="draft"
            ;;
        -p|--publish)
            MODE="publish"
            ;;
        --verify)
            MODE="verify"
            ;;
        --refresh-openssl)
            MODE="refresh-openssl"
            [[ -n "$val" ]] && OPENSSL_ZIP="$val"
            ;;
        --dry-run)
            DRY_RUN=true
            ;;
        --force)
            FORCE=true
            ;;
        --use-local)
            USE_LOCAL=true
            ;;
        --log)
            ENABLE_LOG=true
            ;;
        --no-log)
            ENABLE_LOG=false
            ;;
        -h|--help|help|-help)
            usage
            ;;
        *)
            die "Unknown option: $1 — use --help for usage"
            ;;
    esac
    shift
done

main
