#!/usr/bin/env bash

# Unified COSMIC Overlay Ebuild Bump & QA Script
# Processes packages one at a time with full validation and reporting

set -euo pipefail

# Fixed umask so file modes in generated release archives don't depend on the host
# (vendored crates are extracted with the process umask). Needed for reproducibility.
umask 022

# Get the parent folder, which is the overlay root
__script_dir="$(dirname "$(dirname "$(realpath "$0")")")"
__cosmic_de_dir="${__script_dir}/cosmic-base"

# Use /var/tmp instead of /tmp to avoid running out of disk space on tmpfs mounts
export TMPDIR="${TMPDIR:-/var/tmp}"

# Color codes for output
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    BLUE='\033[0;34m'
    MAGENTA='\033[0;35m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    NC='\033[0m' # No Color
else
    RED='' GREEN='' YELLOW='' BLUE='' MAGENTA='' CYAN='' BOLD='' NC=''
fi

# Global variables
ORIGINAL_TAG=""
GENTOO_VERSION=""
REVISION_BUMP=""
# GENTOO_VERSION without the -rN revision: names the release tag and the top-level
# directory inside the archive (must equal ${P}, which never includes the revision).
BASE_VERSION=""
SINGLE_PACKAGE=""
CREATE_PACKAGE=""
DESCRIPTION_ARG=""
KEEP_TEMP=1          # Default: enabled
NO_UPLOAD=0
NO_COMMIT=0
DRY_RUN=0
STANDALONE=0
VERBOSE=0
DEBUG=0              # Default: disabled (only show on --debug/-d)
ALLOW_NON_FROZEN_VENDORING=0
LOG_FILE=""
TEMP_DIR=""
DISTDIR=""
TIMESTAMP=""

# Repository configuration (can be overridden via environment variables)
COSMIC_EPOCH_REPO="${COSMIC_EPOCH_REPO:-https://github.com/pop-os/cosmic-epoch}"
COSMIC_OVERLAY_REPO="${COSMIC_OVERLAY_REPO:-fsvm88/cosmic-overlay}"

# Reproducibility: fixed timestamp for deterministic archives
# Can be overridden via environment variable
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"

# State tracking
declare -a COMPLETED_PACKAGES=()
declare -a FAILED_PACKAGES=()
declare -a PATCHES_COMMENTED=()
declare -A MISSING_DEPS=()
declare -A QA_ISSUES=()

# Logging functions
function log() {
    echo -e "${*}" | tee -a "${LOG_FILE:-/dev/null}" >&2
}

function log_debug() {
    if [[ $DEBUG -eq 1 ]]; then
        echo -e "${CYAN}[DEBUG]${NC} ${*}" | tee -a "${LOG_FILE:-/dev/null}" >&2
    else
        echo -e "${*}" >> "${LOG_FILE:-/dev/null}"
    fi
}

function log_info() {
    log "${BLUE}[INFO]${NC} $*"
}

function log_success() {
    log "${GREEN}[✓]${NC} $*"
}

function log_warning() {
    log "${YELLOW}[⚠]${NC} $*"
}

function log_error() {
    log "${RED}[✗]${NC} $*"
}

# Helper function to show actionable error messages with context
function error_with_context() {
    local what="$1"        # What failed (brief)
    local cause="$2"       # Why it failed (cause)
    local suggestion="$3"  # How to fix it (suggestion)

    log_error "$what"
    [[ -n "$cause" ]] && log "  → Cause: $cause"
    [[ -n "$suggestion" ]] && log "  → Try: $suggestion"
}

function log_phase() {
    log "${MAGENTA}[PHASE]${NC} $*"
}

# Calculate and validate archive file hashes
# Sets variables: <prefix>_size, <prefix>_blake2b, <prefix>_sha512
# Arguments: pkg filepath prefix (e.g., "src" or "crates")
# Returns: 0 on success, 1 on failure (with error logging)
function calculate_and_validate_hashes() {
    local pkg="$1"
    local filepath="$2"
    local prefix="$3"

    # Declare variables we'll be setting (indirect reference)
    local size blake2b sha512

    # Calculate file size
    size=$(stat -c%s "$filepath") || {
        log_error "[${pkg}] Failed to get ${prefix} archive size"
        return 1
    }
    [[ -n "$size" && "$size" =~ ^[0-9]+$ ]] || {
        log_error "[${pkg}] Invalid ${prefix} archive size: $size"
        return 1
    }

    # Calculate BLAKE2B hash
    blake2b=$(b2sum "$filepath" | awk '{print $1}') || {
        log_error "[${pkg}] Failed to calculate ${prefix} BLAKE2B hash"
        return 1
    }
    [[ -n "$blake2b" && ${#blake2b} -eq 128 ]] || {
        log_error "[${pkg}] Invalid ${prefix} BLAKE2B hash: $blake2b"
        return 1
    }

    # Calculate SHA512 hash
    sha512=$(sha512sum "$filepath" | awk '{print $1}') || {
        log_error "[${pkg}] Failed to calculate ${prefix} SHA512 hash"
        return 1
    }
    [[ -n "$sha512" && ${#sha512} -eq 128 ]] || {
        log_error "[${pkg}] Invalid ${prefix} SHA512 hash: $sha512"
        return 1
    }

    # Set caller's variables via indirect reference
    eval "${prefix}_size='$size'"
    eval "${prefix}_blake2b='$blake2b'"
    eval "${prefix}_sha512='$sha512'"

    return 0
}

function error() {
    log_error "$*"
}

function errorExit() {
    local -r rc="$1"
    shift 1
    error "$*"
    exit "$rc"
}

function push_d() {
    pushd "$*" &>/dev/null || errorExit 5 "could not pushd to $*"
}

function pop_d() {
    popd &>/dev/null || errorExit 6 "could not popd from $PWD"
}

CLEANUP_DIRS_FILES=()
TEMP_FILES_CREATED=()

# Track a temporary file/directory for cleanup
function track_temp() {
    local path="$1"
    TEMP_FILES_CREATED+=("$path")
    log_debug "Tracking temp file: $path"
}

function cleanup() {
    if [[ $KEEP_TEMP -eq 0 ]]; then
        # Clean up all tracked temp files first
        for x in "${TEMP_FILES_CREATED[@]}"; do
            if [[ -e "$x" ]]; then
                log_debug "Removing: ${x}"
                rm -rf "${x}"
            fi
        done

        # Then clean up main directories
        for x in "${CLEANUP_DIRS_FILES[@]}"; do
            if [[ -e "$x" ]]; then
                log_debug "Removing: ${x}"
                rm -rf "${x}"
            fi
        done
    fi
}
trap cleanup EXIT SIGINT SIGTERM

# Convert cosmic version to Gentoo version format
# Example: epoch-1.0.0-alpha.5 → 1.0.0_alpha5
# Example: epoch-1.0.0-beta.1.1 → 1.0.0_beta1_p1
function convert_version() {
    local ver="$1"
    ver="${ver#epoch-}"

    # Handle pre-release versions: -alpha.N, -beta.N, -rc.N
    # Convert to: _alphaN, _betaN, _rcN
    # If there's a second number (N.M), add _pM
    ver="${ver/-alpha\./_alpha}"
    ver="${ver/-beta\./_beta}"
    ver="${ver/-rc\./_rc}"

    # Now handle the second dot if present: alpha.N.M → alphaN_pM
    # Use sed for this complex replacement
    ver=$(echo "$ver" | sed -E 's/_alpha([0-9]+)\.([0-9]+)/_alpha\1_p\2/g')
    ver=$(echo "$ver" | sed -E 's/_beta([0-9]+)\.([0-9]+)/_beta\1_p\2/g')
    ver=$(echo "$ver" | sed -E 's/_rc([0-9]+)\.([0-9]+)/_rc\1_p\2/g')

    echo "$ver"
}

# Validate ORIGINAL_TAG format
# Ensures tag follows epoch-X.Y.Z or similar naming convention
function validate_original_tag() {
    local tag="$1"

    if [[ -z "$tag" ]]; then
        errorExit 100 "ORIGINAL_TAG cannot be empty"
    fi

    # Tag should start with 'epoch-' followed by version-like pattern
    # Allow: epoch-1.0.0, epoch-1.0.0-alpha.1, epoch-1.0.0-beta.2, etc.
    if ! [[ "$tag" =~ ^epoch-[0-9]+\.[0-9]+\.[0-9]+ ]]; then
        errorExit 100 "Invalid tag format: ${tag}
Expected format: epoch-X.Y.Z or epoch-X.Y.Z-{alpha|beta|rc}.N
Examples: epoch-1.0.0, epoch-1.0.0-alpha.1, epoch-1.0.0-beta.2"
    fi

    # Reject tags with suspicious shell metacharacters or control characters
    # Using character class that doesn't need as much escaping
    if [[ "$tag" =~ [\;\|\&\<\>\$\`] ]]; then
        errorExit 100 "Tag contains suspicious characters: ${tag}"
    fi

    log_debug "Tag validation passed: ${tag}"
}

# Validate SINGLE_PACKAGE input
# Ensures package name is sane and won't cause path traversal issues
function validate_single_package() {
    local pkg="$1"

    if [[ -z "$pkg" ]]; then
        return 0  # Empty is OK, means process all packages
    fi

    # Package names should only contain alphanumerics and hyphens
    if ! [[ "$pkg" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        errorExit 101 "Invalid package name: ${pkg}
Package names must contain only alphanumerics, hyphens, underscores, and dots"
    fi

    # Reject suspicious patterns like path traversal
    if [[ "$pkg" =~ \.\. ]] || [[ "$pkg" =~ ^/ ]]; then
        errorExit 101 "Package name cannot contain '..' or start with '/': ${pkg}"
    fi

    log_debug "Package validation passed: ${pkg}"
}

# Escape a string for safe use as a sed replacement (right-hand side of s///)
function sed_escape_replacement() {
    printf '%s' "$1" | sed -e 's/[\/&\\]/\\&/g'
}

# Validate a new package's DESCRIPTION text
# It ends up inside DESCRIPTION="..." in the generated ebuild, so reject
# characters that would break out of that bash string
function validate_description() {
    local desc="$1"

    if [[ -z "$desc" ]]; then
        errorExit 22 "Description cannot be empty"
    fi

    if [[ "$desc" =~ [\"\`\$\\] ]]; then
        errorExit 22 "Description contains characters not allowed (\", \`, \$, \\\\): ${desc}"
    fi
}

# Validate repository paths for sanity
# Ensures repo paths don't contain suspicious elements that could cause issues
function validate_repo_path() {
    local path_desc="$1"
    local path="$2"

    if [[ -z "$path" ]]; then
        errorExit 102 "${path_desc} cannot be empty"
    fi

    # Reject obvious malicious patterns
    if [[ "$path" =~ [\;\|\&\<\>\`\'\"] ]]; then
        errorExit 102 "${path_desc} contains shell metacharacters: ${path}"
    fi

    # Check if it's a URL, path should look reasonable
    if [[ "$path" == https://* ]] || [[ "$path" == http://* ]]; then
        # URLs should be well-formed
        if ! [[ "$path" =~ ^https?://[a-zA-Z0-9._-]+(/[a-zA-Z0-9._/-]*)?$ ]]; then
            errorExit 102 "Invalid repository URL: ${path}"
        fi
    fi

    log_debug "${path_desc} validation passed"
}

# Manifest race condition prevention
# When multiple script instances run on different packages in the same cosmic-base/ directory,
# they can corrupt the Manifest file. This happens because:
#
# Instance A (package cosmic-edit):
#   1. Read Manifest (contains entries for N packages)
#   2. Add entry for cosmic-edit
#   3. Write Manifest back
#
# Instance B (package cosmic-settings, starting simultaneously):
#   1. Read Manifest (contains entries for N packages) <- sees state BEFORE A's write
#   2. Add entry for cosmic-settings
#   3. Write Manifest back <- OVERWRITES A's changes! Instance A's edit is lost
#
# Result: Manifest is corrupted, one package's entry is missing
#
# SOLUTION: Use file locking around Manifest operations
# - acquire_manifest_lock: Obtain exclusive lock on Manifest file
# - release_manifest_lock: Release the lock
# - MANIFEST_LOCK_FD: File descriptor used for lock (defaults to 200)
#
# This serializes Manifest modifications across concurrent script invocations.

MANIFEST_LOCK_FD=200

function acquire_manifest_lock() {
    local pkg="$1"
    local lock_dir="${__cosmic_de_dir}/${pkg}"

    # Use directory as lock to avoid permission issues with lock files
    if ! mkdir -p "${lock_dir}/.manifest.lock" 2>/dev/null; then
        log_warning "[${pkg}] Could not acquire Manifest lock - proceeding without lock (may cause corruption if concurrent)"
        return 1
    fi

    log_debug "[${pkg}] Acquired Manifest lock"
    return 0
}

function release_manifest_lock() {
    local pkg="$1"
    local lock_dir="${__cosmic_de_dir}/${pkg}"

    if [[ -d "${lock_dir}/.manifest.lock" ]]; then
        if rmdir "${lock_dir}/.manifest.lock" 2>/dev/null; then
            log_debug "[${pkg}] Released Manifest lock"
        fi
    fi
}

# Map -sys crates to Gentoo packages
function map_sys_crate_to_package() {
    local crate="$1"
    case "$crate" in
        "dirs-sys"|"drm-sys"|"inotify-sys"|"libbz2-rs-sys"|"linux-raw-sys"|"cosmic-settings-sys")
            # Raw bindings, no system lib needed
            echo ""
            ;;
        "bzip2-sys") echo "app-arch/bzip2:0" ;;
        "clang-sys") echo "llvm-core/clang" ;;
        "gbm-sys") echo "media-libs/mesa:0" ;;
        "gettext-sys") echo "sys-devel/gettext:0" ;;
        "gio-sys"|"glib-sys"|"gobject-sys") echo "dev-libs/glib:2" ;;
        "gstreamer-sys") echo "media-libs/gstreamer:1.0" ;;
        "gstreamer-app-sys"|"gstreamer-audio-sys"|"gstreamer-base-sys"|"gstreamer-pbutils-sys"|"gstreamer-tag-sys"|"gstreamer-video-sys")
            echo "media-libs/gstreamer:1.0 media-libs/gst-plugins-base:1.0"
            ;;
        "input-sys") echo "dev-libs/libinput:0/10" ;;
        "libdbus-sys") echo "sys-apps/dbus:0" ;;
        "libdisplay-info-sys") echo "media-libs/libdisplay-info:0" ;;
        "libflatpak-sys") echo "sys-apps/flatpak:0" ;;
        "libseat-sys") echo "sys-auth/seatd:0" ;;
        "libspa-sys"|"pipewire-sys") echo "media-video/pipewire:0" ;;
        "libudev-sys") echo "virtual/libudev:0" ;;
        "openssl-sys") echo "dev-libs/openssl:0/3" ;;
        "pam-sys") echo "sys-libs/pam:0" ;;
        "wayland-sys") echo "dev-libs/wayland:0" ;;
        "zstd-sys") echo "app-arch/zstd:0" ;;
        "liblzma-sys") echo "app-arch/xz-utils:0" ;;
        "libpulse-sys") echo "media-libs/libpulse:0" ;;
        "pixman-sys") echo "x11-libs/pixman:0" ;;
        *)
            log_warning "Unknown -sys crate: ${crate}"
            echo "UNKNOWN:${crate}"
            ;;
    esac
}

# Initialize logging (state file removed - no resume mode)
function init_logging() {
    TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
    LOG_FILE="${__script_dir}/.bump-${GENTOO_VERSION}-${TIMESTAMP}.log"

    log_info "Log file: ${LOG_FILE}"
}

# Update gitignore
function update_gitignore() {
    local gitignore="${__script_dir}/.gitignore"

    if [[ ! -f "$gitignore" ]]; then
        log_info "Creating .gitignore"
        cat > "$gitignore" <<EOF
.bump-*.log
EOF
    else
        if ! grep -q ".bump-\*.log" "$gitignore"; then
            log_info "Adding bump log files to .gitignore"
            echo ".bump-*.log" >> "$gitignore"
        fi
    fi
}

# Manifest backup/restore helpers
function backup_manifest() {
    local pkg="$1"
    push_d "${__cosmic_de_dir}/${pkg}"
    if [[ -f "Manifest" ]]; then
        cp "Manifest" "Manifest.backup"
        log_debug "[${pkg}] Manifest backed up"
    fi
    pop_d
}

function restore_manifest() {
    local pkg="$1"
    push_d "${__cosmic_de_dir}/${pkg}"
    if [[ -f "Manifest.backup" ]]; then
        mv "Manifest.backup" "Manifest"
        log_debug "[${pkg}] Manifest restored from backup"
    fi
    pop_d
}

function cleanup_manifest_backup() {
    local pkg="$1"
    push_d "${__cosmic_de_dir}/${pkg}"
    rm -f "Manifest.backup"
    log_debug "[${pkg}] Manifest backup cleaned up"
    pop_d
}

# Rollback package on failure
# Arguments: pkg phase [cleanup_ebuild] [cleanup_workdir]
# cleanup_ebuild: if 1, remove the generated ebuild file
# cleanup_workdir: if 1, run 'ebuild clean' to clear work directory
function rollback_package() {
    local pkg="$1"
    local phase="${2:-unknown}"
    local cleanup_ebuild="${3:-0}"
    local cleanup_workdir="${4:-0}"

    log_debug "[${pkg}] Rolling back from phase: ${phase}"

    # Always restore Manifest if it was modified
    if ! restore_manifest "$pkg" 2>&1; then
        log_warning "[${pkg}] Manifest restore failed or not needed (may not have been modified)"
    fi

    # Always clean up Manifest.backup to prevent partial state leakage
    push_d "${__cosmic_de_dir}/${pkg}"
    if [[ -f "Manifest.backup" ]]; then
        rm -f "Manifest.backup"
        log_debug "[${pkg}] Cleaned up Manifest.backup"
    fi
    pop_d

    # Remove generated ebuild if requested
    if [[ $cleanup_ebuild -eq 1 ]]; then
        push_d "${__cosmic_de_dir}/${pkg}"
        rm -f "${pkg}-${GENTOO_VERSION}.ebuild"
        rm -f "${pkg}-${GENTOO_VERSION}.ebuild.backup"

        # Clean workdir if requested
        if [[ $cleanup_workdir -eq 1 ]]; then
            ebuild "${pkg}-${GENTOO_VERSION}.ebuild" clean >/dev/null 2>&1 || true
        fi

        # Try to restore from git
        if ! git checkout -- "${pkg}-${GENTOO_VERSION}.ebuild" 2>&1 | tee -a "${LOG_FILE}"; then
            log_warning "[${pkg}] Could not restore ebuild from git (may not be tracked)"
        else
            log_debug "[${pkg}] Restored ebuild from git"
        fi
        pop_d
    fi

    # Clean up unified archive
    local unified_archive="${pkg}-${GENTOO_VERSION}.full.tar.zst"
    if [[ -f "${DISTDIR}/${unified_archive}" ]]; then
        log_debug "[${pkg}] Cleaning up failed unified archive from DISTDIR"
        rm -f "${DISTDIR}/${unified_archive}"
    fi
    rm -f "${TEMP_DIR}/${unified_archive}"
}

# Execute a phase with standard error handling
# Arguments: pkg phase_name phase_function [cleanup_ebuild] [cleanup_workdir]
# Returns: 0 on success, 1 on failure
# Note: run_phase function removed - phases now handle errors directly in process_package()

# Retry a command with exponential backoff
# Arguments: max_attempts command [args...]
# Returns: 0 on success, 1 on failure
function retry_with_backoff() {
    local max_attempts="$1"
    shift
    local -a cmd=("$@")
    local attempt=1
    local wait_time=2

    while [[ $attempt -le $max_attempts ]]; do
        if "${cmd[@]}"; then
            return 0
        fi

        if [[ $attempt -lt $max_attempts ]]; then
            log_warning "Attempt ${attempt}/${max_attempts} failed, retrying in ${wait_time}s..."
            sleep "$wait_time"
            # Exponential backoff: 2s, 4s, 8s, etc
            wait_time=$((wait_time * 2))
        fi

        ((attempt++))
    done

    log_error "All ${max_attempts} attempts failed"
    return 1
}

# Check environment and tools
function check_environment() {
    log_phase "Checking environment..."

    local tools=("git" "git-lfs" "gh" "cargo" "just" "ebuild" "pkgdev" "pkgcheck" "zstd" "b2sum" "sha512sum" "jq" "curl")
    for tool in "${tools[@]}"; do
        if ! command -v "$tool" &>/dev/null; then
            errorExit 2 "${tool} not found in PATH - required for this script"
        fi
        log_debug "Found: ${tool}"
    done

    # The git-lfs binary alone is not enough: `git archive` only exports real LFS
    # content if the smudge filter is configured (`git lfs install`). Otherwise the
    # release tarballs silently contain ~130-byte pointer files (see 1.12.0).
    if [[ -n "${GIT_LFS_SKIP_SMUDGE:-}" ]]; then
        errorExit 2 "GIT_LFS_SKIP_SMUDGE is set: LFS files would be packaged as pointers. Unset it and retry"
    fi
    if [[ -z "$(git config --get filter.lfs.smudge)" ]]; then
        errorExit 2 "git-lfs filter is not configured: tarballs would contain LFS pointer files. Run: git lfs install"
    fi

    # Check GitHub CLI auth
    if ! gh auth status &>/dev/null; then
        error_with_context \
            "[${pkg}] GitHub CLI not authenticated" \
            "gh command exists but user not logged in" \
            "gh auth login"
        errorExit 3 "Authentication required"
    fi

    # Validate repository paths
    validate_repo_path "COSMIC_EPOCH_REPO" "$COSMIC_EPOCH_REPO"
    validate_repo_path "COSMIC_OVERLAY_REPO" "$COSMIC_OVERLAY_REPO"

    # Check DISTDIR
    if [[ -f /etc/portage/make.conf ]]; then
        # shellcheck disable=SC1091
        source /etc/portage/make.conf
    fi

    if [[ -z "${DISTDIR}" ]]; then
        DISTDIR="/var/cache/distfiles"
        log_warning "DISTDIR not set, using default: ${DISTDIR}"
    fi

    if [[ ! -w "${DISTDIR}" ]]; then
        errorExit 6 "DISTDIR (${DISTDIR}) is not writable"
    fi

    log_success "Environment check passed"
}

# Validate preconditions before processing begins
function validate_preconditions() {
    log_phase "Validating preconditions..."

    # Ensure clean git working directory (no uncommitted/staged changes)
    log_debug "Checking git working directory state..."
    local dirty=$(git status --porcelain 2>/dev/null)
    if [[ -n "$dirty" ]]; then
        log_error "Git working directory has uncommitted or unstaged changes:"
        echo "$dirty" | sed 's/^/  /'
        errorExit 9 "Please commit, stash, or clean working directory before running this script"
    fi

    # Clear any stale staged files from previous interrupted runs (safety measure)
    git reset HEAD --quiet 2>/dev/null || true
    log_debug "Git index reset to ensure clean state"

    # Verify GitHub connectivity
    log_debug "Testing GitHub connectivity..."
    if ! gh api -H "Accept: application/vnd.github+json" "/repos/${COSMIC_OVERLAY_REPO}" &>/dev/null; then
        errorExit 7 "Cannot reach GitHub repository ${COSMIC_OVERLAY_REPO}"
    fi

    # Check DISTDIR has adequate space (needs ~200MB per package)
    log_debug "Checking DISTDIR space..."
    local available_space=$(df "${DISTDIR}" | awk 'NR==2 {print $4}')
    if [[ -z "$available_space" ]] || [[ $available_space -lt 204800 ]]; then
        errorExit 8 "DISTDIR has insufficient space (need ~200MB per package, have ~${available_space}KB)"
    fi

    log_success "Preconditions validated"
}

# Clone or reuse cosmic-epoch repository
# Validate archive names for safety
# Prevents path traversal, special characters, and collision risks
function validate_archive_names() {
    local pkg="$1"

    local archive_source="${pkg}-${GENTOO_VERSION}.tar.zst"
    local archive_crates="${pkg}-${GENTOO_VERSION}-crates.tar.zst"

    # Check for suspicious characters or patterns in package name
    if [[ "${pkg}" =~ [^a-zA-Z0-9_-] ]]; then
        log_error "Invalid package name: '${pkg}' contains suspicious characters"
        return 1
    fi

    # Check archive names don't contain path traversal
    if [[ "${archive_source}" == *".."* ]] || [[ "${archive_crates}" == *".."* ]]; then
        log_error "Archive name validation failed: path traversal detected"
        return 1
    fi

    # Validate version string doesn't contain path separators
    if [[ "${GENTOO_VERSION}" =~ / ]]; then
        log_error "Invalid version string: '${GENTOO_VERSION}' contains path separators"
        return 1
    fi

    return 0
}

function prepare_cosmic_epoch() {
    log_phase "Preparing cosmic-epoch repository..."

    # Create new clone
    TEMP_DIR=$(mktemp -d -t cosmic-bump.XXXXXX)
    log_info "Created temp directory: ${TEMP_DIR}"

    # Verify TEMP_DIR is writable (fail early if not)
    if [[ ! -w "${TEMP_DIR}" ]]; then
        errorExit 11 "TEMP_DIR (${TEMP_DIR}) is not writable"
    fi

    CLEANUP_DIRS_FILES+=("${TEMP_DIR}")

    push_d "${TEMP_DIR}"
    log_info "Cloning cosmic-epoch..."
    git clone --recurse-submodules "$COSMIC_EPOCH_REPO" || \
        errorExit 12 "could not clone cosmic-epoch repository"

    push_d "cosmic-epoch"

    # Verify tag exists
    if ! git tag | grep -q "^${ORIGINAL_TAG}\$"; then
        errorExit 15 "Tag ${ORIGINAL_TAG} does not exist in repository"
    fi

    log_info "Checking out tag: ${ORIGINAL_TAG}"
    git switch -d "${ORIGINAL_TAG}" || errorExit 13 "could not switch to tag ${ORIGINAL_TAG}"

    log_info "Updating submodules..."
    git submodule update --recursive --force || errorExit 14 "could not update submodules"

    pop_d # cosmic-epoch
    pop_d # TEMP_DIR

    log_success "cosmic-epoch prepared at ${TEMP_DIR}/cosmic-epoch"
}

# Look up the upstream repository URL of a cosmic-epoch submodule by its path,
# using cosmic-epoch's .gitmodules on master (repo names do not always match
# the package name, e.g. pop-launcher -> pop-os/launcher).
# Prints the URL on stdout.
function resolve_submodule_url() {
    local pkg="$1"
    local gitmodules="${TEMP_DIR}/epoch.gitmodules"

    curl -fsSL "${COSMIC_EPOCH_REPO}/raw/master/.gitmodules" -o "${gitmodules}" || return 1

    local key path name=""
    while read -r key path; do
        if [[ "${path}" == "${pkg}" ]]; then
            name="${key#submodule.}"
            name="${name%.path}"
            break
        fi
    done < <(git config -f "${gitmodules}" --get-regexp '^submodule\..*\.path$')
    [[ -z "${name}" ]] && return 1

    local url
    url=$(git config -f "${gitmodules}" --get "submodule.${name}.url") || return 1
    url="${url%/}"
    url="${url%.git}"
    echo "${url}"
}

# Standalone mode: clone only the package's own repository at ORIGINAL_TAG, laid out
# like a cosmic-epoch submodule so that all later phases work unchanged.
function prepare_single_repo() {
    log_phase "Preparing single repository for ${SINGLE_PACKAGE} (standalone mode)..."

    TEMP_DIR=$(mktemp -d -t cosmic-bump.XXXXXX)
    log_info "Created temp directory: ${TEMP_DIR}"

    if [[ ! -w "${TEMP_DIR}" ]]; then
        errorExit 11 "TEMP_DIR (${TEMP_DIR}) is not writable"
    fi

    CLEANUP_DIRS_FILES+=("${TEMP_DIR}")
    mkdir -p "${TEMP_DIR}/cosmic-epoch"

    local repo_url
    repo_url=$(resolve_submodule_url "${SINGLE_PACKAGE}") || \
        errorExit 16 "could not find ${SINGLE_PACKAGE} in cosmic-epoch .gitmodules"
    log_info "Upstream repository: ${repo_url}"

    git ls-remote --exit-code --tags "${repo_url}" "refs/tags/${ORIGINAL_TAG}" >/dev/null || \
        errorExit 15 "Tag ${ORIGINAL_TAG} does not exist in ${repo_url}"

    log_info "Cloning ${repo_url} at ${ORIGINAL_TAG}..."
    git clone --depth 1 --branch "${ORIGINAL_TAG}" --recurse-submodules --shallow-submodules \
        "${repo_url}" "${TEMP_DIR}/cosmic-epoch/${SINGLE_PACKAGE}" || \
        errorExit 12 "could not clone ${repo_url}"

    log_success "${SINGLE_PACKAGE} prepared at ${TEMP_DIR}/cosmic-epoch/${SINGLE_PACKAGE}"
}

# Create a brand-new package skeleton (9999 live ebuild + metadata.xml) from the
# templates under scripts/ebuild_template/, then commit it as its own commit.
# The versioned ebuild for GENTOO_VERSION is generated later, from the release
# template, by phase_bump_new() as part of the normal per-package pipeline.
function create_package_skeleton() {
    local pkg="$CREATE_PACKAGE"
    local pkg_dir="${__cosmic_de_dir}/${pkg}"
    local template_dir="${__script_dir}/scripts/ebuild_template"

    log_phase "[${pkg}] Creating new package skeleton..."

    if [[ ! -d "${TEMP_DIR}/cosmic-epoch/${pkg}" ]]; then
        errorExit 20 "Cannot create package '${pkg}': not found as a cosmic-epoch submodule at tag ${ORIGINAL_TAG}
This tool can only create packages that are genuine cosmic-epoch submodules."
    fi

    if [[ -e "$pkg_dir" ]]; then
        errorExit 21 "Cannot create package '${pkg}': ${pkg_dir} already exists"
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would create package skeleton (9999 ebuild + metadata.xml)"
        return 0
    fi

    local desc_escaped pkg_escaped
    desc_escaped=$(sed_escape_replacement "$DESCRIPTION_ARG")
    pkg_escaped=$(sed_escape_replacement "$pkg")

    mkdir -p "$pkg_dir"

    sed -e "s/@PKGNAME@/${pkg_escaped}/g" -e "s/@DESCRIPTION@/${desc_escaped}/g" \
        "${template_dir}/TEMPLATE-9999.ebuild" > "${pkg_dir}/${pkg}-9999.ebuild"

    sed -e "s/@PKGNAME@/${pkg_escaped}/g" \
        "${template_dir}/TEMPLATE-metadata.xml" > "${pkg_dir}/metadata.xml"

    push_d "$pkg_dir"
    git add "${pkg}-9999.ebuild" metadata.xml

    if [[ $NO_COMMIT -eq 1 ]]; then
        log_info "[${pkg}] --no-commit set, skeleton staged but not committed"
    else
        if git commit -m "cosmic-base/${pkg}: add package skeleton" -- "${pkg}-9999.ebuild" metadata.xml 2>&1 | tee -a "${LOG_FILE}"; then
            log_success "[${pkg}] Skeleton committed"
        else
            log_warning "[${pkg}] Skeleton commit failed, but files are staged"
        fi
    fi
    pop_d

    log_success "[${pkg}] Package skeleton created: ${pkg}-9999.ebuild, metadata.xml"
}

# PHASE 4 (new-package variant): Generate the versioned ebuild directly from the
# release template, instead of phase_bump's find-existing-candidate logic (there
# is no prior versioned ebuild to use as a template for a brand-new package).
function phase_bump_new() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 4: Ebuild bump (new package, from release template)"

    push_d "${__cosmic_de_dir}/${pkg}"

    local ebuild_file="${pkg}-${GENTOO_VERSION}.ebuild"
    local template_dir="${__script_dir}/scripts/ebuild_template"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would create ${ebuild_file} from release template"
        pop_d
        return 0
    fi

    local desc_escaped
    desc_escaped=$(sed_escape_replacement "$DESCRIPTION_ARG")

    sed -e "s/@DESCRIPTION@/${desc_escaped}/g" \
        "${template_dir}/TEMPLATE-release.ebuild" > "${ebuild_file}"

    if ! grep -q "SRC_URI=" "${ebuild_file}"; then
        log_error "[${pkg}] No SRC_URI found in generated ebuild"
        rm -f "${ebuild_file}"
        pop_d
        return 1
    fi

    git add "${ebuild_file}" || log_warning "[${pkg}] Could not git add ebuild"

    log_success "[${pkg}] Ebuild created: ${ebuild_file}"
    pop_d
    return 0
}

# Check if a package is a meta-package (no source, just dependencies)
function is_meta_package() {
    local pkg="$1"
    # cosmic-meta and pop-theme-meta are meta packages
    [[ "$pkg" == "cosmic-meta" ]] || [[ "$pkg" == "pop-theme-meta" ]]
}

# Generate list of packages to process
function get_package_list() {
    if [[ -n "${SINGLE_PACKAGE}" ]]; then
        echo "${SINGLE_PACKAGE}"
        return
    fi

    push_d "${__cosmic_de_dir}"
    for pkg_dir in cosmic-* xdg-desktop-portal-cosmic pop-launcher; do
        if [[ -d "${pkg_dir}" ]]; then
            echo "${pkg_dir}"
        fi
    done | sort
    pop_d
}

# PHASE 1: Generate source archive (deterministic)
# Creates a reproducible source tarball from the git submodule
function phase_source_archive() {
    local pkg="$1"
    local submodule_path="$2"

    log_phase "[${pkg}] Phase 1: Create unified archive"

    local submodule_dir="${TEMP_DIR}/cosmic-epoch/${submodule_path}"

    if [[ ! -d "${submodule_dir}" ]]; then
        log_warning "[${pkg}] Submodule directory not found: ${submodule_dir}"
        return 1
    fi

    # Check if this is a meta package (no sources or build files)
    # A package needs archiving if it has actual content:
    # - Cargo.toml (Rust packages)
    # - Makefile or justfile (build system packages)
    # - src/ directory (C/C++ or other languages)
    if [[ ! -f "${submodule_dir}/Cargo.toml" ]] && \
       [[ ! -f "${submodule_dir}/Makefile" ]] && \
       [[ ! -f "${submodule_dir}/justfile" ]] && \
       [[ ! -d "${submodule_dir}/src" ]]; then
        log_info "[${pkg}] Meta package detected (no sources), skipping archive"
        return 0
    fi

    local archive_name="${pkg}-${GENTOO_VERSION}.full.tar.zst"
    local archive_path="${TEMP_DIR}/${archive_name}"

    # Remove existing archive if present
    if [[ -f "${archive_path}" ]]; then
        log_debug "[${pkg}] Removing existing archive"
        rm -f "${archive_path}"
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would create ${archive_name}"
        return 0
    fi

    # Create working directory for archive assembly
    local work_dir
    work_dir=$(mktemp -d -t "archive-build-${pkg}-XXXXXX")
    track_temp "${work_dir}"
    log_debug "[${pkg}] Archive working directory: ${work_dir}"

    push_d "${submodule_dir}"

    # Get the commit SHA for reproducibility (not tag, which can move)
    local commit_sha
    commit_sha=$(git rev-parse HEAD)
    log_debug "[${pkg}] Creating archive from commit: ${commit_sha}"

    # Single timestamp for every file in the archive: the upstream commit time.
    # Derived from the source (not from "now"), so rebuilding the same tag gives
    # the same bytes, and it matches the mtimes git archive gives tracked files.
    local source_epoch
    source_epoch=$(git log -1 --format=%ct "${commit_sha}")
    log_debug "[${pkg}] Archive mtime (upstream commit time): ${source_epoch}"

    # Extract source code (excludes .git automatically with git archive)
    log_info "[${pkg}] Extracting source code..."
    # tar.umask is pinned: git archive derives file modes from it, and it is user-configurable.
    if ! git -c tar.umask=0002 archive \
        --format=tar \
        --prefix="${pkg}-${BASE_VERSION}/" \
        "${commit_sha}" \
        | tar -xf - -C "${work_dir}"; then
        error_with_context \
            "[${pkg}] Failed to extract source code" \
            "git archive or tar extraction failed" \
            "Check: git repository status, disk space, tar availability"
        pop_d
        return 1
    fi

    pop_d

    # If the package has a justfile with an `xdgen` recipe, run it before vendoring.
    # xdgen generates desktop entries/appstream metadata (via its own cargo crate)
    # that must exist so its dependencies get picked up by cargo vendor below.
    local pkg_work="${work_dir}/${pkg}-${BASE_VERSION}"
    if [[ -f "${pkg_work}/justfile" ]] && grep -q "^xdgen:" "${pkg_work}/justfile"; then
        log_info "[${pkg}] Running 'just xdgen'..."
        push_d "${pkg_work}"
        if ! just xdgen; then
            error_with_context \
                "[${pkg}] just xdgen failed" \
                "xdgen recipe in justfile did not complete successfully" \
                "Check: cd ${pkg_work} && just xdgen"
            pop_d
            return 1
        fi
        pop_d
    fi

    # Now handle Rust vendoring if Cargo.toml exists
    if [[ -f "${pkg_work}/Cargo.toml" ]]; then
        log_info "[${pkg}] Processing Rust dependencies (cargo vendor --locked)..."

        # Create temporary CARGO_HOME for this package to avoid conflicts
        local temp_cargo_home
        temp_cargo_home=$(mktemp -d -t "cargo-home-${pkg}-XXXXXX")
        track_temp "${temp_cargo_home}"
        log_debug "[${pkg}] Using temporary CARGO_HOME: ${temp_cargo_home}"

        # Save current CARGO_HOME (if set) and restore after vendor
        local saved_cargo_home="${CARGO_HOME:-}"
        export CARGO_HOME="${temp_cargo_home}"

        push_d "${pkg_work}"

        local vendor_failed=0

        # Create .cargo directory for config output
        mkdir -p .cargo

        # If .cargo/config.toml already exists, add a newline before appending vendor output
        if [[ -f .cargo/config.toml ]]; then
            echo >> .cargo/config.toml
        fi

        # Run cargo vendor with --locked for reproducibility
        # cargo vendor outputs the config.toml to stdout, so we redirect it to the proper location
        local vendor_lock_flag="--locked"
        if [[ $ALLOW_NON_FROZEN_VENDORING -eq 1 ]]; then
            log_warning "[${pkg}] Running cargo vendor WITHOUT --locked (--allow-non-frozen-vendoring active)"
            vendor_lock_flag=""
        fi

        log_debug "[${pkg}] Running cargo vendor ${vendor_lock_flag}..."
        # shellcheck disable=SC2086
        if ! cargo vendor ${vendor_lock_flag} >> .cargo/config.toml 2>/dev/null; then
            error_with_context \
                "[${pkg}] cargo vendor failed" \
                "Rust dependency vendoring failed" \
                "Check Cargo.toml syntax, disk space, or run: cd ${pkg_work} && cargo vendor --locked"
            vendor_failed=1
        fi

        # Validate cargo vendor output
        if [[ $vendor_failed -eq 0 ]]; then
            if [[ ! -f ".cargo/config.toml" ]] || [[ ! -s ".cargo/config.toml" ]]; then
                error_with_context \
                    "[${pkg}] cargo vendor output is missing or empty" \
                    ".cargo/config.toml not created" \
                    "Check disk space and Cargo.toml validity"
                vendor_failed=1
            elif [[ ! -d "vendor" ]] || [[ -z "$(ls -A vendor 2>/dev/null)" ]]; then
                error_with_context \
                    "[${pkg}] vendor directory is missing or empty" \
                    "Rust crates were not downloaded/vendored" \
                    "Check Cargo.toml has dependencies, network access works"
                vendor_failed=1
            fi
        fi

        # Restore previous CARGO_HOME
        log_debug "[${pkg}] Cleaning up temporary CARGO_HOME"

        pop_d
        rm -rf "${temp_cargo_home}"
        if [[ -n "${saved_cargo_home}" ]]; then
            export CARGO_HOME="${saved_cargo_home}"
        else
            unset CARGO_HOME
        fi

        if [[ $vendor_failed -eq 1 ]]; then
            return 1
        fi
    fi

    # Create deterministic archive with git excluded
    log_info "[${pkg}] Creating unified archive..."
    push_d "${work_dir}"

    # Reproducible: fixed mtime, sorted entries, no owner info. File modes are
    # normalised by --mode (tar -x applies the umask only for non-root, so root and non-root builders would otherwise differ). zstd output is
    # independent of -T thread count, so -T0 is safe.
    if ! tar \
        --exclude='.git' \
        --sort=name \
        --owner=0 --group=0 --numeric-owner \
        --mtime="@${source_epoch}" \
        --mode='u+rwX,go=rX,go-w' \
        -cf - "${pkg}-${BASE_VERSION}" \
        | zstd --long=31 -17 -T0 -o "${archive_path}"; then
        error_with_context \
            "[${pkg}] Failed to create archive" \
            "tar or zstd compression failed" \
            "Check: disk space in ${TEMP_DIR}, zstd availability"
        pop_d
        return 1
    fi

    pop_d

    local archive_size archive_blake2b archive_sha512
    archive_size=$(stat -c%s "${archive_path}")
    archive_blake2b=$(b2sum "${archive_path}" | awk '{print $1}')
    archive_sha512=$(sha512sum "${archive_path}" | awk '{print $1}')
    log_success "[${pkg}] Unified archive: ${archive_name} (${archive_size} bytes)"
    log_debug "[${pkg}] BLAKE2B: ${archive_blake2b}"
    log_debug "[${pkg}] SHA512:  ${archive_sha512}"

    # Clean up intermediate archive build directory to save space
    if [[ -d "${work_dir}" ]]; then
        log_debug "[${pkg}] Cleaning up archive build directory: ${work_dir}"
        rm -rf "${work_dir}"
    fi

    return 0
}

# PHASE 2: Deprecated - merged into Phase 1
# This function is kept for compatibility but does nothing
function phase_crates_tarball() {
    local pkg="$1"
    local submodule_path="$2"

    log_debug "[${pkg}] phase_crates_tarball deprecated - functionality merged into phase_source_archive"
    return 0
}

# PHASE 3: Write Manifest entries for unified archive
# We are the source of truth - these hashes are authoritative
function phase_manifest_write() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 2: Write Manifest entries"

    local source_zst="${pkg}-${GENTOO_VERSION}.full.tar.zst"
    local source_path="${TEMP_DIR}/${source_zst}"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would copy archive to DISTDIR and write Manifest"
        return 0
    fi

    # Check if archive exists (meta packages skip this phase)
    if [[ ! -f "${source_path}" ]]; then
        log_debug "[${pkg}] No unified archive found (meta package or Phase 1 skipped)"
        return 0
    fi

    # Verify package directory exists
    if [[ ! -d "${__cosmic_de_dir}/${pkg}" ]]; then
        log_error "[${pkg}] Package directory not found: ${__cosmic_de_dir}/${pkg}"
        return 1
    fi

    # Backup existing Manifest before any modifications
    backup_manifest "$pkg"

    push_d "${__cosmic_de_dir}/${pkg}"

    # Acquire Manifest lock to prevent race conditions with concurrent script instances
    # This ensures only one script modifies the Manifest at a time
    acquire_manifest_lock "$pkg" || log_warning "[${pkg}] Could not acquire Manifest lock - race conditions possible"

    # Ensure Manifest file exists
    touch "Manifest"

    # Process source archive
    log_debug "[${pkg}] Processing source archive: ${source_zst}"

    # Copy to DISTDIR
    if ! cp "${source_path}" "${DISTDIR}/"; then
        log_error "[${pkg}] Failed to copy source archive to DISTDIR"
        release_manifest_lock "$pkg"
        pop_d
        return 1
    fi

    # Sanity check: verify DISTDIR copy matches source byte-for-byte
    if ! cmp -s "${source_path}" "${DISTDIR}/${source_zst}"; then
        log_error "[${pkg}] DISTDIR copy does not match source (byte-for-byte check failed)"
        rm -f "${DISTDIR}/${source_zst}"
        release_manifest_lock "$pkg"
        pop_d
        return 1
    fi

    # Calculate hashes from TEMP copy (source of truth)
    local src_size src_blake2b src_sha512
    if ! calculate_and_validate_hashes "$pkg" "${source_path}" "src"; then
        release_manifest_lock "$pkg"
        pop_d
        return 1
    fi

    # Remove old entry and write new one (using temp file for atomic operation)
    local manifest_temp=$(mktemp)
    track_temp "${manifest_temp}"
    grep -v "^DIST ${source_zst}" "Manifest" > "${manifest_temp}" || true
    echo "DIST ${source_zst} ${src_size} BLAKE2B ${src_blake2b} SHA512 ${src_sha512}" >> "${manifest_temp}"
    mv "${manifest_temp}" "Manifest"
    chmod 644 "Manifest"

    log_success "[${pkg}] Source archive entry written:"
    log_info "  File: ${source_zst}"
    log_info "  Size: ${src_size} bytes"
    log_info "  BLAKE2B: ${src_blake2b}"
    log_info "  SHA512:  ${src_sha512}"



    # Release lock after all Manifest modifications are complete
    release_manifest_lock "$pkg"

    pop_d
    log_success "[${pkg}] Manifest entries written successfully"
    return 0
}

# Upload and verify a single file to GitHub with byte-for-byte verification
# Arguments: local_file filename
# Returns: 0 on success, 1 on failure
function upload_and_verify() {
    local local_file="$1"
    local filename="$2"

    log_info "Uploading ${filename}..."

    # Upload with retry
    # NOTE: Capture exit code from retry_with_backoff (tee would return 0)
    retry_with_backoff 3 gh release upload "${BASE_VERSION}" "${local_file}" \
        --repo "$COSMIC_OVERLAY_REPO" --clobber 2>&1 | tee -a "${LOG_FILE}"
    local upload_exit=${PIPESTATUS[0]}

    if [[ $upload_exit -ne 0 ]]; then
        error_with_context \
            "Failed to upload ${filename}" \
            "gh release upload command failed" \
            "Check: GitHub release exists (gh release view ${BASE_VERSION}), auth valid (gh auth status), network OK"
        return 1
    fi

    log_success "Uploaded ${filename}"

    # Wait for CDN propagation
    local sleep_duration=$((5 + RANDOM % 6))
    log_info "Waiting ${sleep_duration}s for CDN propagation..."
    sleep "$sleep_duration"

    # Download for verification
    local verify_temp
    verify_temp=$(mktemp -d)
    track_temp "$verify_temp"

    # NOTE: Capture exit code from retry_with_backoff (tee would return 0)
    retry_with_backoff 2 gh release download "${BASE_VERSION}" \
        --repo "$COSMIC_OVERLAY_REPO" --pattern "${filename}" --dir "${verify_temp}" 2>&1 | tee -a "${LOG_FILE}"
    local download_exit=${PIPESTATUS[0]}

    if [[ $download_exit -ne 0 ]]; then
        error_with_context \
            "Failed to download ${filename} for verification" \
            "gh release download command failed (may be network or auth issue)" \
            "Check: gh auth status, network connectivity, release visibility"
        rm -rf "${verify_temp}"
        return 1
    fi

    # Byte-for-byte comparison (more reliable than hash comparison)
    if ! cmp -s "${local_file}" "${verify_temp}/${filename}"; then
        error_with_context \
            "Byte-for-byte verification FAILED for ${filename}" \
            "File on GitHub differs from local copy (data corruption or upload issue)" \
            "Delete the asset and retry: gh release delete-asset ${BASE_VERSION} ${filename} --yes"
        # Clean up corrupted file from DISTDIR to prevent reuse
        rm -f "${local_file}"
        log_debug "Removed corrupted file from DISTDIR: ${filename}"
        rm -rf "${verify_temp}"
        return 1
    fi

    rm -rf "${verify_temp}"
    log_success "Verified ${filename} - byte-for-byte match"
    return 0
}

# PHASE 4: Upload both archives to GitHub
# PHASE 3: Upload unified archive to GitHub (before ebuild fetch!)
function phase_upload() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 3: Upload archive to GitHub"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would upload archive to GitHub"
        return 0
    fi

    if [[ $NO_UPLOAD -eq 1 ]]; then
        log_warning "[${pkg}] Skipping GitHub upload (--no-upload specified)"
        return 0
    fi

    local source_zst="${pkg}-${GENTOO_VERSION}.full.tar.zst"
    local source_path="${DISTDIR}/${source_zst}"

    # Check if archive exists (meta packages don't have archives)
    if [[ ! -f "${source_path}" ]]; then
        log_debug "[${pkg}] No archive to upload (meta package)"
        return 0
    fi

    # Ensure release exists
    if ! ensure_github_release; then
        error_with_context \
            "[${pkg}] Failed to ensure GitHub release exists" \
            "GitHub release creation/verification failed" \
            "Check: gh auth status, network OK, or create manually: gh release create ${BASE_VERSION}"
        return 1
    fi

    log_info "[${pkg}] Uploading unified archive..."
    if ! upload_and_verify "${source_path}" "${source_zst}"; then
        log_error "[${pkg}] Archive upload/verification failed"
        return 1
    fi

    log_success "[${pkg}] Archive uploaded and verified successfully"
    return 0
}

# PHASE 4: Bump ebuild
function phase_bump() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 4: Ebuild bump"

    push_d "${__cosmic_de_dir}/${pkg}"

    local ebuild_file="${pkg}-${GENTOO_VERSION}.ebuild"

    # Check if already exists (always overwrite, no resume mode)
    if [[ -f "${ebuild_file}" ]]; then
        log_warning "[${pkg}] Ebuild exists, overwriting"
        rm -f "${ebuild_file}"
    fi

    # Find template
    local template_file=""
    local candidates=()
    for f in "${pkg}"-*.ebuild; do
        [[ "$f" == *-9999.ebuild ]] && continue
        [[ -e "$f" ]] && candidates+=("$f")
    done

    if [[ ${#candidates[@]} -gt 0 ]]; then
        template_file=$(printf '%s\n' "${candidates[@]}" | sort -V | tail -n1)
    else
        template_file="${pkg}-9999.ebuild"
    fi

    if [[ ! -f "${template_file}" ]]; then
        log_error "[${pkg}] Template file not found: ${template_file}"
        pop_d
        return 1
    fi

    log_debug "[${pkg}] Using template: ${template_file}"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would create ${ebuild_file}"
        pop_d
        return 0
    fi

    # Copy and transform
    cp "${template_file}" "${ebuild_file}"

    # The template is the newest existing ebuild, which may itself be a -rN using
    # ${PVR}. Normalise explicitly so the convention never leaks into other versions:
    #  - plain bump (no -rN): ${PV}, the default everywhere
    #  - -rN bump: ${PVR}, because the archive was rebuilt and needs a new distfile
    #    name so users re-fetch it. It stays in the ${PV} release and unpacks to ${P}.
    # Ebuild-only revisions (same archive) are hand-written and keep ${PV}.
    if [[ -n "${REVISION_BUMP}" ]]; then
        sed -i 's|\${PN}-\${PV}\.full\.tar\.zst|${PN}-${PVR}.full.tar.zst|' "${ebuild_file}"
    else
        sed -i 's|\${PN}-\${PVR}\.full\.tar\.zst|${PN}-${PV}.full.tar.zst|' "${ebuild_file}"
    fi

    # Update VERGEN variables if present
    if grep -q "VERGEN_GIT" "${ebuild_file}"; then
        log_debug "[${pkg}] Updating VERGEN variables..."

        # Get git information from the submodule
        local submodule_path="${pkg}"

        if [[ -d "${TEMP_DIR}/cosmic-epoch/${submodule_path}" ]]; then
            push_d "${TEMP_DIR}/cosmic-epoch/${submodule_path}"

            local commit_date=$(git log -1 --format=%cd)
            local commit_sha=$(git rev-parse HEAD)

            pop_d

            log_debug "[${pkg}] VERGEN_GIT_COMMIT_DATE='${commit_date}'"
            log_debug "[${pkg}] VERGEN_GIT_SHA=${commit_sha}"

            # Update the variables in the ebuild
            if ! sed -i \
                -e "s|^\texport VERGEN_GIT_COMMIT_DATE=.*|\texport VERGEN_GIT_COMMIT_DATE='${commit_date}'|" \
                -e "s|^\texport VERGEN_GIT_SHA=.*|\texport VERGEN_GIT_SHA=${commit_sha}|" \
                "${ebuild_file}"; then
                log_error "[${pkg}] sed failed to update VERGEN variables"
                pop_d
                return 1
            fi
        else
            log_warning "[${pkg}] Submodule not found, cannot update VERGEN variables"
        fi
    fi

    # Verify SRC_URI exists (skip for meta-packages as they don't have source)
    if ! is_meta_package "$pkg" && ! grep -q "SRC_URI=" "${ebuild_file}"; then
        log_error "[${pkg}] No SRC_URI found in ebuild"
        rm -f "${ebuild_file}"
        pop_d
        return 1
    fi

    git add "${ebuild_file}" || log_warning "[${pkg}] Could not git add ebuild"

    log_success "[${pkg}] Ebuild created: ${ebuild_file}"
    pop_d
    return 0
}

# PHASE 5: Verify fetch works with our Manifest entries
# We do NOT run 'ebuild digest' - our Manifest entries are authoritative
function phase_verify_fetch() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 5: Verify fetch"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would verify ebuild fetch"
        return 0
    fi

    push_d "${__cosmic_de_dir}/${pkg}"

    local ebuild_file="${pkg}-${GENTOO_VERSION}.ebuild"

    if [[ ! -f "${ebuild_file}" ]]; then
        log_error "[${pkg}] Ebuild not found: ${ebuild_file}"
        pop_d
        return 1
    fi

    # Verify that portage can fetch with our Manifest entries
    # This confirms our hashes are correctly written
    # Note: Files are already in DISTDIR, so this mainly validates the Manifest format
    log_info "[${pkg}] Verifying Manifest entries are valid..."

    # NOTE: Use PIPESTATUS to capture ebuild exit code (tee always returns 0)
    ebuild "${ebuild_file}" fetch 2>&1 | tee -a "${LOG_FILE}"
    local fetch_exit=${PIPESTATUS[0]}

    if [[ $fetch_exit -ne 0 ]]; then
        log_error "[${pkg}] ebuild fetch failed - Manifest entries may be incorrect"
        pop_d
        return 1
    fi

    log_success "[${pkg}] Manifest entries verified via fetch"
    pop_d
    return 0
}

# PHASE 6: Check system dependencies
function phase_sysdeps() {
    local pkg="$1"
    local submodule_path="$2"

    log_phase "[${pkg}] Phase 6: System dependency check"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would analyze system dependencies"
        return 0
    fi

    if [[ ! -d "${TEMP_DIR}/cosmic-epoch/${submodule_path}" ]]; then
        log_warning "[${pkg}] Submodule not found, skipping sysdeps check"
        return 0
    fi

    push_d "${TEMP_DIR}/cosmic-epoch/${submodule_path}"

    if [[ ! -f "Cargo.toml" ]]; then
        pop_d
        return 0
    fi

    log_debug "[${pkg}] Analyzing cargo dependencies..."
    local sys_crates=$(cargo tree 2>/dev/null | grep -oE '[A-Za-z0-9-]+-sys' | sort -u || echo "")

    if [[ -z "$sys_crates" ]]; then
        log_debug "[${pkg}] No -sys crates found"
        pop_d
        return 0
    fi

    # Get ebuild dependencies
    local ebuild_file="${__cosmic_de_dir}/${pkg}/${pkg}-${GENTOO_VERSION}.ebuild"
    local ebuild_deps=""
    if [[ -f "$ebuild_file" ]]; then
        ebuild_deps=$(grep -E '^\s*(DEPEND|RDEPEND|BDEPEND)=' "$ebuild_file" || echo "")
    fi

    local missing=()
    while IFS= read -r crate; do
        [[ -z "$crate" ]] && continue
        local gentoo_pkg=$(map_sys_crate_to_package "$crate")
        if [[ -n "$gentoo_pkg" ]] && [[ "$gentoo_pkg" != UNKNOWN:* ]]; then
            # Check if any part of the package is in ebuild
            local found=0
            for pkg_part in $gentoo_pkg; do
                local pkg_name=$(echo "$pkg_part" | cut -d: -f1)
                if echo "$ebuild_deps" | grep -q "$pkg_name"; then
                    found=1
                    break
                fi
            done

            if [[ $found -eq 0 ]]; then
                missing+=("${crate}:${gentoo_pkg}")
            fi
        fi
    done <<< "$sys_crates"

    pop_d

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_warning "[${pkg}] Missing dependencies detected: ${#missing[@]}"
        MISSING_DEPS["$pkg"]="${missing[*]}"
        for dep in "${missing[@]}"; do
            log_debug "  - ${dep}"
        done
    else
        log_success "[${pkg}] All system dependencies accounted for"
    fi

    return 0
}

# PHASE 7: Test src_prepare
function phase_prepare() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 7: Test src_prepare"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would test src_prepare"
        return 0
    fi

    push_d "${__cosmic_de_dir}/${pkg}"

    local ebuild_file="${pkg}-${GENTOO_VERSION}.ebuild"

    if [[ ! -f "${ebuild_file}" ]]; then
        log_error "[${pkg}] Ebuild not found: ${ebuild_file}"
        pop_d
        return 1
    fi

    log_debug "[${pkg}] Testing unpack and prepare phases..."

    # First attempt
    # NOTE: Pipe ebuild output to tee, then check PIPESTATUS[0] for ebuild exit code
    # (tee always returns 0, so we need PIPESTATUS to get actual command result)
    ebuild "${ebuild_file}" clean unpack prepare 2>&1 | tee -a "${LOG_FILE}"
    local ebuild_exit=${PIPESTATUS[0]}

    if [[ $ebuild_exit -eq 0 ]]; then
        ebuild "${ebuild_file}" clean >/dev/null 2>&1
        log_success "[${pkg}] src_prepare test passed"
        pop_d
        return 0
    fi

    # Check if it's a PATCHES error
    log_warning "[${pkg}] src_prepare failed, checking for PATCHES issue..."

    if ! grep -q "^PATCHES=" "${ebuild_file}"; then
        log_error "[${pkg}] src_prepare failed (not PATCHES related)"
        ebuild "${ebuild_file}" clean >/dev/null 2>&1
        pop_d
        return 1
    fi

    # Try commenting out PATCHES - more defensive approach
    log_info "[${pkg}] Commenting out PATCHES block..."
    cp "${ebuild_file}" "${ebuild_file}.backup"

    # Use awk to safely comment out PATCHES definition and its contents
    # Handles both single-line PATCHES="..." and multi-line PATCHES=(...) arrays
    local temp_file=$(mktemp)
    track_temp "${temp_file}"
    awk '
        /^PATCHES=/ {
            if (!patches_seen) {
                print "# PATCHES commented out during bump due to patch failure - needs manual review"
                print "# " $0
                patches_seen = 1
                in_patches = 1
            }
            next
        }
        in_patches == 1 {
            if (/^\)/) {
                print "# " $0
                in_patches = 0
            } else if (/^[[:space:]]*$/) {
                # Empty lines within patches stay empty
                print ""
            } else {
                print "# " $0
            }
            next
        }
        { print }
    ' "${ebuild_file}" > "${temp_file}"

    if [[ ! -s "${temp_file}" ]]; then
        log_error "[${pkg}] Failed to process PATCHES (output empty)"
        mv "${ebuild_file}.backup" "${ebuild_file}"
        rm -f "${temp_file}"
        ebuild "${ebuild_file}" clean >/dev/null 2>&1
        pop_d
        return 1
    fi

    mv "${temp_file}" "${ebuild_file}"

    # Retry
    log_info "[${pkg}] Retrying src_prepare with PATCHES commented..."
    if ebuild "${ebuild_file}" clean unpack prepare 2>&1 | tee -a "${LOG_FILE}"; then
        ebuild "${ebuild_file}" clean >/dev/null 2>&1
        log_warning "[${pkg}] src_prepare passed with PATCHES commented"
        PATCHES_COMMENTED+=("$pkg")

        pop_d
        return 0
    else
        # Still failing, restore
        log_error "[${pkg}] src_prepare still failing even with PATCHES commented"
        mv "${ebuild_file}.backup" "${ebuild_file}"
        ebuild "${ebuild_file}" clean >/dev/null 2>&1
        pop_d
        return 1
    fi
}

# PHASE 8: QA scan
function phase_qa() {
    local pkg="$1"

    log_phase "[${pkg}] Phase 8: QA scan"

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would run QA scan"
        return 0
    fi

    log_debug "[${pkg}] Running pkgcheck scan..."
    local qa_output=$(pkgcheck scan --color false "cosmic-base/${pkg}" 2>&1 || true)

    if [[ -n "$qa_output" ]]; then
        log_warning "[${pkg}] QA issues found:"
        echo "$qa_output" | tee -a "${LOG_FILE}"
        QA_ISSUES["$pkg"]="$qa_output"
    else
        log_success "[${pkg}] No QA issues found"
    fi

    return 0
}

# PHASE 9: Commit changes
function phase_commit() {
    local pkg="$1"
    local submodule_path="$2"

    log_phase "[${pkg}] Phase 9: Commit changes"

    if [[ $NO_COMMIT -eq 1 ]]; then
        log_info "[${pkg}] --no-commit set, skipping commit"
        return 0
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "[${pkg}] DRY-RUN: Would commit changes"
        return 0
    fi

    push_d "${__cosmic_de_dir}/${pkg}"

    local ebuild_file="${pkg}-${GENTOO_VERSION}.ebuild"

    # Stage files - verify success before committing
    # Note: Meta-packages don't have Manifest (no SRC_URI), so only add if it exists
    if [[ -f "Manifest" ]]; then
        if ! git add "${ebuild_file}" Manifest 2>&1 | tee -a "${LOG_FILE}"; then
            error_with_context \
                "[${pkg}] Failed to stage ${ebuild_file} and Manifest" \
                "git add command failed (file permission or repo issue)" \
                "Check: git status, files exist, repo is clean: git status"
            pop_d
            return 1
        fi
    else
        # Meta-package: only stage ebuild
        if ! git add "${ebuild_file}" 2>&1 | tee -a "${LOG_FILE}"; then
            error_with_context \
                "[${pkg}] Failed to stage ${ebuild_file}" \
                "git add command failed (file permission or repo issue)" \
                "Check: git status, files exist, repo is clean: git status"
            pop_d
            return 1
        fi
    fi

    # Verify files were actually staged
    local staged_files=$(git diff --cached --name-only 2>/dev/null)
    if [[ -z "${staged_files}" ]]; then
        error_with_context \
            "[${pkg}] No files were staged" \
            "git add did not stage ${ebuild_file}" \
            "Verify files exist: ls -la ${ebuild_file}, check git status"
        pop_d
        return 1
    fi

    # Build commit message
    local msg="cosmic-base/${pkg}: add ${GENTOO_VERSION}"

    # Check if PATCHES were commented
    local patches_commented=0
    for p in "${PATCHES_COMMENTED[@]}"; do
        if [[ "$p" == "$pkg" ]]; then
            patches_commented=1
            break
        fi
    done

    if [[ $patches_commented -eq 1 ]] || [[ -n "${MISSING_DEPS[$pkg]:-}" ]]; then
        msg="${msg}"$'\n\n'

        if [[ $patches_commented -eq 1 ]]; then
            msg="${msg}PATCHES commented out due to patch application failure."$'\n'
            msg="${msg}Manual review and patch updates required."$'\n'
        fi

        if [[ -n "${MISSING_DEPS[$pkg]:-}" ]]; then
            msg="${msg}Missing system dependencies detected - see bump report."$'\n'
        fi
    fi

    # Commit
    if git commit -m "$msg" 2>&1 | tee -a "${LOG_FILE}"; then
        log_success "[${pkg}] Changes committed"
        # Clean up backup files
        rm -f "${ebuild_file}.backup"
        cleanup_manifest_backup "$pkg"
    else
        log_warning "[${pkg}] Commit failed, but changes are staged"
    fi

    pop_d
    return 0
}

# Ensure GitHub release exists
function ensure_github_release() {
    if [[ $NO_UPLOAD -eq 1 ]] || [[ $DRY_RUN -eq 1 ]]; then
        return 0
    fi

    # Check if release exists, create if needed
    if ! gh release view "${BASE_VERSION}" --repo "$COSMIC_OVERLAY_REPO" &>/dev/null; then
        log_info "Creating GitHub release ${BASE_VERSION}..."
        if ! gh release create "${BASE_VERSION}" \
            --repo "$COSMIC_OVERLAY_REPO" \
            --title "${BASE_VERSION}" \
            --notes "Script-generated source and crates archives for COSMIC ${GENTOO_VERSION}"; then
            log_error "Failed to create GitHub release"
            return 1
        fi
    fi
    return 0
}

# Process a single package
function process_package() {
    local pkg="$1"
    local pkg_num="$2"
    local total_pkgs="$3"

    log ""
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log "${BOLD}[${pkg_num}/${total_pkgs}] Processing: ${pkg}${NC}"
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

    # Ensure git index is clean before processing this package
    # This ensures any failures/interruptions in previous packages cannot affect this one
    log_debug "[${pkg}] Ensuring clean git index..."
    if ! git reset HEAD --quiet 2>/dev/null; then
        log_warning "[${pkg}] Could not reset git index (may be in inconsistent state)"
    fi

    # Validate archive names (safety check)
    if ! validate_archive_names "$pkg"; then
        log_error "[${pkg}] Archive name validation failed"
        FAILED_PACKAGES+=("$pkg:validation")
        return 1
    fi

    # Check if this is a meta-package (no source code, just dependencies)
    if is_meta_package "$pkg"; then
        log_info "[${pkg}] Meta-package detected (no sources, simplified: bump → QA → commit)"

        # Meta-packages: Phase 5, 9, 10 (bump, QA, commit - skipping 1-4, 6-8)
        if ! phase_bump "$pkg"; then
            FAILED_PACKAGES+=("$pkg:bump")
            push_d "${__cosmic_de_dir}/${pkg}"
            rm -f "${pkg}-${GENTOO_VERSION}.ebuild"
            pop_d
            return 1
        fi

        phase_qa "$pkg"

        phase_commit "$pkg" "$pkg"

        COMPLETED_PACKAGES+=("$pkg")
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${GREEN}[${pkg_num}/${total_pkgs}] ✓ Completed: ${pkg} (meta-package)${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        return 0
    fi

    # Find submodule path (for regular packages with source code)
    local submodule_path="$pkg"
    if [[ ! -d "${TEMP_DIR}/cosmic-epoch/${pkg}" ]]; then
        log_warning "[${pkg}] Submodule not found in cosmic-epoch, skipping"
        return 0
    fi

    # Execute phases - 9-phase architecture (Manifest written BEFORE upload to fail fast on hash issues):
    # 1: Unified archive (source + crates)  2: Write Manifest (hashes from TEMP_DIR)
    # 3: Upload (verify byte-for-byte)  4: Bump  5: Verify fetch  6: Sysdeps  7: Prepare  8: QA  9: Commit

    # Phase 1: Unified archive
    if ! phase_source_archive "$pkg" "$submodule_path"; then
        FAILED_PACKAGES+=("$pkg:archive")
        rollback_package "$pkg" "archive"
        return 1
    fi

    # Phase 2: Write Manifest (we are the source of truth)
    if ! phase_manifest_write "$pkg"; then
        FAILED_PACKAGES+=("$pkg:manifest_write")
        rollback_package "$pkg" "manifest_write"
        return 1
    fi

    # Phase 3: Upload unified archive to GitHub (before ebuild fetch!)
    if ! phase_upload "$pkg"; then
        FAILED_PACKAGES+=("$pkg:upload")
        rollback_package "$pkg" "upload"
        return 1
    fi

    # Phase 4: Bump ebuild (new packages generate directly from the release
    # template; there is no prior versioned ebuild to use as a candidate)
    if [[ "$pkg" == "$CREATE_PACKAGE" ]]; then
        if ! phase_bump_new "$pkg"; then
            FAILED_PACKAGES+=("$pkg:bump")
            rollback_package "$pkg" "bump" 1
            return 1
        fi
    else
        if ! phase_bump "$pkg"; then
            FAILED_PACKAGES+=("$pkg:bump")
            rollback_package "$pkg" "bump" 1
            return 1
        fi
    fi

    # Phase 5: Verify fetch (validates our Manifest entries work)
    if ! phase_verify_fetch "$pkg"; then
        FAILED_PACKAGES+=("$pkg:verify_fetch")
        rollback_package "$pkg" "verify_fetch" 1
        return 1
    fi

    # Phase 6: System dependencies (non-fatal)
    phase_sysdeps "$pkg" "$submodule_path"

    # Phase 7: src_prepare test
    if ! phase_prepare "$pkg"; then
        FAILED_PACKAGES+=("$pkg:prepare")
        rollback_package "$pkg" "prepare" 1 1
        return 1
    fi

    # Phase 8: QA scan (non-fatal)
    phase_qa "$pkg"

    # Phase 9: Commit
    phase_commit "$pkg" "$submodule_path"

    COMPLETED_PACKAGES+=("$pkg")
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log "${GREEN}[${pkg_num}/${total_pkgs}] ✓ Completed: ${pkg}${NC}"
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log ""
    return 0
}

# Legacy batch upload function (kept for compatibility, but uploads happen per-package now)
function upload_to_github() {
    if [[ $NO_UPLOAD -eq 1 ]]; then
        log_info "GitHub upload was handled per-package during processing"
        return 0
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        log_info "DRY-RUN: Per-package uploads would have occurred during processing"
        return 0
    fi

    log_info "All package tarballs were uploaded during individual package processing"
    return 0
}

# Generate final report
function generate_report() {
    log ""
    log "${BOLD}╔═══════════════════════════════════════════════════════════════════════╗${NC}"
    log "${BOLD}║       COSMIC OVERLAY BUMP REPORT: ${GENTOO_VERSION}                        ║${NC}"
    log "${BOLD}╚═══════════════════════════════════════════════════════════════════════╝${NC}"
    log ""
    log "Upstream Tag:     ${ORIGINAL_TAG}"
    log "Gentoo Version:   ${GENTOO_VERSION}"
    log "Log File:         ${LOG_FILE}"
    log ""
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log "${BOLD}PACKAGE SUMMARY${NC}"
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log ""
    local completed_count=${#COMPLETED_PACKAGES[@]}
    local failed_count=${#FAILED_PACKAGES[@]}
    log "Total Packages:   $(( completed_count + failed_count ))"
    log "  ${GREEN}✓${NC} Completed:    ${completed_count}"
    log "  ${RED}✗${NC} Failed:       ${failed_count}"
    log ""

    if [[ ${completed_count} -gt 0 ]]; then
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${GREEN}✓ COMPLETED PACKAGES${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        for pkg in "${COMPLETED_PACKAGES[@]}"; do
            local marker=""
            local patches_count=${#PATCHES_COMMENTED[@]}
            if [[ ${patches_count} -gt 0 ]]; then
                for p in "${PATCHES_COMMENTED[@]}"; do
                    if [[ "$p" == "$pkg" ]]; then
                        marker=" ${YELLOW}⚠ PATCHES COMMENTED${NC}"
                        break
                    fi
                done
            fi
            log "  ${GREEN}✓${NC} ${pkg}${marker}"
        done
        log ""
    fi

    local failed_count_check=${#FAILED_PACKAGES[@]}
    if [[ ${failed_count_check} -gt 0 ]]; then
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${RED}✗ FAILED PACKAGES${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        for pkg_phase in "${FAILED_PACKAGES[@]}"; do
            local pkg="${pkg_phase%:*}"
            local phase="${pkg_phase#*:}"
            log "  ${RED}✗${NC} ${pkg}"
            log "    Phase:  ${phase}"
            log "    Action: Review logs and fix manually"
            log ""
        done
    fi

    local patches_count_check=${#PATCHES_COMMENTED[@]}
    if [[ ${patches_count_check} -gt 0 ]]; then
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${YELLOW}⚠ PATCHES COMMENTED (Manual Review Required)${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        for pkg in "${PATCHES_COMMENTED[@]}"; do
            log "  • ${pkg}"
            log "    Reason: Patch application failed during src_prepare"
            log "    File:   cosmic-base/${pkg}/${pkg}-${GENTOO_VERSION}.ebuild"
            log "    Action: Review patches in files/ directory, update or remove"
            log ""
        done
    fi

    if [[ -n "$CREATE_PACKAGE" ]]; then
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${YELLOW}⚠ NEW PACKAGE CREATED (Manual Review Required)${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        log "  • ${CREATE_PACKAGE}"
        log "    The generated ebuild's src_install/src_configure are copied from the"
        log "    template as a starting guess - the pipeline only validates through"
        log "    src_prepare, never an actual compile/install. Review and adjust:"
        log "      cosmic-base/${CREATE_PACKAGE}/${CREATE_PACKAGE}-${GENTOO_VERSION}.ebuild"
        log "    If this package should be installed by default, add it to"
        log "    cosmic-meta's RDEPEND."
        log ""
    fi

    local missing_deps_count=${#MISSING_DEPS[@]}
    if [[ ${missing_deps_count} -gt 0 ]]; then
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${YELLOW}⚠ MISSING SYSTEM DEPENDENCIES (Manual Review Required)${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        for pkg in "${!MISSING_DEPS[@]}"; do
            log "  ${pkg}:"
            IFS=' ' read -ra deps <<< "${MISSING_DEPS[$pkg]}"
            for dep in "${deps[@]}"; do
                local crate="${dep%:*}"
                local gentoo="${dep#*:}"
                log "    Missing: ${gentoo}"
                log "    Crate:   ${crate}"
            done
            log "    Note:    Add to DEPEND or RDEPEND as appropriate"
            log ""
        done
    fi

    local qa_issues_count=${#QA_ISSUES[@]}
    if [[ ${qa_issues_count} -gt 0 ]]; then
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log "${YELLOW}⚠ QA ISSUES (Manual Review Required)${NC}"
        log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        log ""
        for pkg in "${!QA_ISSUES[@]}"; do
            log "  ${pkg}:"
            echo "${QA_ISSUES[$pkg]}" | sed 's/^/    /' | tee -a "${LOG_FILE}"
            log ""
        done
    fi

    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log "${BOLD}NEXT STEPS${NC}"
    log "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log ""

    if [[ ${#FAILED_PACKAGES[@]} -gt 0 ]]; then
        log "1. Fix failed packages and re-run:"
        for pkg_phase in "${FAILED_PACKAGES[@]}"; do
            local pkg="${pkg_phase%:*}"
            log "   ./scripts/bump_and_qa_ebuild.sh ${ORIGINAL_TAG} -p ${pkg}"
        done
        log ""
    fi

    if [[ ${#PATCHES_COMMENTED[@]} -gt 0 ]]; then
        log "2. Review and update commented PATCHES"
        log ""
    fi

    if [[ ${#MISSING_DEPS[@]} -gt 0 ]]; then
        log "3. Add missing system dependencies to affected ebuilds"
        log ""
    fi

    if [[ ${#QA_ISSUES[@]} -gt 0 ]]; then
        log "4. Address QA issues"
        log ""
    fi

    log "To clean temp:   ./scripts/bump_and_qa_ebuild.sh ${ORIGINAL_TAG} --clean-temp"
    log ""
    log "${BOLD}═══════════════════════════════════════════════════════════════════════${NC}"
}

# Usage
# Load configuration from file
function load_config() {
    local config="${HOME}/.cosmic-bump.conf"
    if [[ -f "$config" ]]; then
        log_debug "Loading configuration from: $config"
        # shellcheck disable=SC1090
        source "$config"
    fi
}

function usage() {
    cat << EOF
Usage: $0 [OPTIONS] <cosmic-epoch-tag>

Process COSMIC packages: generate tarballs, bump ebuilds, and run QA checks.

ARGUMENTS:
  <cosmic-epoch-tag>    Tag from cosmic-epoch repo (e.g., epoch-1.0.0-beta.3)

OPTIONS:
  -r<N>, --revision <N>       Gentoo revision bump (e.g., -r1)
  -p, --package <pkg>         Process single package only
  -c, --create <pkg>          Create a brand-new package (requires --description).
                              Package must exist as a cosmic-epoch submodule at
                              <cosmic-epoch-tag>. Generates the 9999 live ebuild
                              and metadata.xml from scripts/ebuild_template/,
                              commits them, then runs the normal pipeline to
                              produce the versioned ebuild, Manifest, and upload.
  --description <text>       Description for the new package (required with -c)
  --allow-non-frozen-vendoring
                              Run cargo vendor without --locked (requires -p).
                              Use when upstream forgot to bump Cargo.lock.
  --standalone                Bump a single package (requires -p) from a tag in its
                              own upstream repo, without cloning cosmic-epoch. Use
                              when upstream tags one repo (e.g. epoch-1.9.1) with no
                              matching cosmic-epoch tag. Relies on sibling pins
                              being minor-series (=cosmic-base/X-\$(ver_cut 1-2)*).
  --clean-temp                Remove temp directory on exit
  --no-upload                 Skip GitHub release upload
  --no-commit                 Don't commit changes
  -n, --dry-run               Show what would be done
  -v, --verbose               Enable verbose logging
  -d, --debug                 Enable debug logging (detailed info on operations)
  -h, --help                  Show this help

ENVIRONMENT VARIABLES:
  COSMIC_EPOCH_REPO      URL to cosmic-epoch repository
                         (default: https://github.com/pop-os/cosmic-epoch)
  COSMIC_OVERLAY_REPO    GitHub repo for releasing tarballs
                         (default: fsvm88/cosmic-overlay)
  DISTDIR                Directory for downloaded files
                         (default: /var/cache/distfiles)

CONFIGURATION FILE:
  ~/.cosmic-bump.conf    Optional config file with environment variables
                         Example:
                           COSMIC_EPOCH_REPO="https://github.com/myorg/cosmic-epoch"
                           COSMIC_OVERLAY_REPO="myuser/cosmic-overlay"
                           DISTDIR="/mnt/distfiles"
                         CLI arguments override config file settings

EXAMPLES:
  # Process all packages for beta.3
  $0 epoch-1.0.0-beta.3

  # Process single package
  $0 epoch-1.0.0-beta.3 -p cosmic-edit

  # Bump a package whose Cargo.lock was not updated by upstream
  $0 epoch-1.0.0-beta.3 -p cosmic-edit --allow-non-frozen-vendoring

  # Bump one package from its own repo tag (no cosmic-epoch tag exists)
  $0 --standalone -p cosmic-greeter epoch-1.9.1

  # Create a brand-new package
  $0 epoch-1.4.0 -c cosmic-newthing --description "new thing for COSMIC DE"

  # Dry-run to see what would happen
  $0 -n epoch-1.0.0-beta.3

  # Use alternative repository
  COSMIC_OVERLAY_REPO=myuser/cosmic-overlay $0 epoch-1.0.0-beta.3

EOF
}

# Main
function main() {
    # Load configuration file first (can be overridden by CLI args)
    load_config

    # Parse arguments
    local args=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -r*)
                REVISION_BUMP="$1"
                shift
                ;;
            --revision)
                REVISION_BUMP="-r${2}"
                shift 2
                ;;
            -p|--package)
                SINGLE_PACKAGE="$2"
                shift 2
                ;;
            -c|--create)
                CREATE_PACKAGE="$2"
                shift 2
                ;;
            --description)
                DESCRIPTION_ARG="$2"
                shift 2
                ;;
            --clean-temp)
                KEEP_TEMP=0
                shift
                ;;
            --no-upload)
                NO_UPLOAD=1
                shift
                ;;
            --no-commit)
                NO_COMMIT=1
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=1
                shift
                ;;
            -v|--verbose)
                VERBOSE=1
                shift
                ;;
            -d|--debug)
                DEBUG=1
                shift
                ;;
            --allow-non-frozen-vendoring)
                ALLOW_NON_FROZEN_VENDORING=1
                shift
                ;;
            --standalone)
                STANDALONE=1
                shift
                ;;
            -*)
                error "Unknown option: $1"
                usage
                exit 1
                ;;
            *)
                args+=("$1")
                shift
                ;;
        esac
    done

    if [[ ${#args[@]} -lt 1 ]]; then
        error "Missing required argument: <cosmic-epoch-tag>"
        usage
        exit 1
    fi

    ORIGINAL_TAG="${args[0]}"

    # Validate inputs early to fail fast on bad inputs
    validate_original_tag "$ORIGINAL_TAG"
    validate_single_package "$SINGLE_PACKAGE"

    if [[ $STANDALONE -eq 1 ]] && [[ -z "$SINGLE_PACKAGE" ]]; then
        errorExit 1 "--standalone requires -p/--package"
    fi
    if [[ $STANDALONE -eq 1 ]] && [[ -n "$CREATE_PACKAGE" ]]; then
        errorExit 1 "--standalone cannot be combined with -c/--create"
    fi

    if [[ $ALLOW_NON_FROZEN_VENDORING -eq 1 ]] && [[ -z "$SINGLE_PACKAGE" ]]; then
        errorExit 1 "--allow-non-frozen-vendoring requires -p/--package to target exactly one package"
    fi

    if [[ -n "$CREATE_PACKAGE" ]]; then
        validate_single_package "$CREATE_PACKAGE"

        if [[ -z "$DESCRIPTION_ARG" ]]; then
            errorExit 1 "-c/--create requires --description \"<text>\" to be set"
        fi
        validate_description "$DESCRIPTION_ARG"

        if [[ -n "$SINGLE_PACKAGE" ]] && [[ "$SINGLE_PACKAGE" != "$CREATE_PACKAGE" ]]; then
            errorExit 1 "-c/--create and -p/--package cannot target different packages"
        fi

        # Restrict processing to only the newly created package
        SINGLE_PACKAGE="$CREATE_PACKAGE"
    fi

    local base_version=$(convert_version "${ORIGINAL_TAG}")

    BASE_VERSION="${base_version}"
    if [[ -n "$REVISION_BUMP" ]]; then
        GENTOO_VERSION="${base_version}${REVISION_BUMP}"
    else
        GENTOO_VERSION="${base_version}"
    fi

    log_info "COSMIC Overlay Bump & QA Script"
    log_info "Upstream tag: ${ORIGINAL_TAG}"
    log_info "Gentoo version: ${GENTOO_VERSION}"
    log ""

    # Initialize
    init_logging
    update_gitignore
    check_environment
    validate_preconditions
    if [[ $STANDALONE -eq 1 ]]; then
        prepare_single_repo
    else
        prepare_cosmic_epoch
    fi

    if [[ -n "$CREATE_PACKAGE" ]]; then
        create_package_skeleton
    fi

    # Get package list
    local packages=()
    while IFS= read -r pkg; do
        packages+=("$pkg")
    done < <(get_package_list)

    local total=${#packages[@]}

    # Warn if no packages found
    if [[ $total -eq 0 ]]; then
        log_warning "No packages found to process!"
        if [[ -n "${SINGLE_PACKAGE}" ]]; then
            log_error "Single package specified (-p ${SINGLE_PACKAGE}) was not found in cosmic-base/"
            errorExit 1 "Package not found"
        else
            log_error "No packages found in cosmic-base/ directory"
            errorExit 1 "Empty package list"
        fi
    fi

    log_info "Processing ${total} package(s)"
    log ""

    # Process packages
    local pkg_num=0
    for pkg in "${packages[@]}"; do
        pkg_num=$((pkg_num + 1))
        process_package "$pkg" "$pkg_num" "$total" || true
    done

    # Upload to GitHub
    upload_to_github

    # Generate report
    generate_report

    log_success "All done!"

    if [[ $KEEP_TEMP -eq 1 ]]; then
        log_info "Temp directory kept at: ${TEMP_DIR}"
        log_info "To clean up: $0 ${ORIGINAL_TAG} --clean-temp"
    fi
}

main "$@"
