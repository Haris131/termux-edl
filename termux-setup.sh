#!/usr/bin/env bash
# Termux EDL Setup Script
# Installs the dependencies needed to run EDL in Termux.
#
# Usage:
#   bash termux-setup.sh          # install everything
#   bash termux-setup.sh --check  # only verify what is already installed
#
# Notes:
#   - Run this inside Termux, not in a proot/chroot.
#   - keystone-engine is optional (only used by -asm/-disasm). It cannot be
#     built with CMake >= 4 unless its old CMake policies are patched, so the
#     script skips it by default. Set EDL_INSTALL_KEYSTONE=1 to build a patched
#     copy from source (slow, several minutes on a phone).

set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

CHECK_ONLY=0
if [[ "${1:-}" == "--check" ]]; then
    CHECK_ONLY=1
fi

info() { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }
die()  { err "$*"; exit 1; }

# ---------------------------------------------------------------------------
# Environment checks
# ---------------------------------------------------------------------------
if [[ -z "${PREFIX:-}" || ! -d /data/data/com.termux/files/usr ]]; then
    die "This script must be run inside Termux (Android). On Linux use autoinstall.sh instead."
fi

command -v pkg >/dev/null 2>&1 || die "'pkg' not found. Is this really Termux?"
command -v python >/dev/null 2>&1 || die "'python' not found. Run: pkg install python"

if [[ $CHECK_ONLY -eq 0 ]]; then
    # -----------------------------------------------------------------------
    # System packages
    # -----------------------------------------------------------------------
    info "Updating package lists..."
    # A stale/broken mirror should not abort the whole setup.
    pkg update -y || warn "pkg update failed; continuing with the current package lists."

    # Required for EDL itself (python + libusb + USB permission helper).
    CORE_PKGS=(python python-pip libusb termux-api clang make binutils pkg-config)

    # Prebuilt Termux packages. Installing these avoids pip trying to compile
    # cryptography (needs Rust) / lxml (needs libxml2) from source.
    OPTIONAL_PKGS=(
        python-cryptography
        python-pynacl
        python-bcrypt
        python-lxml
        python-pillow
        openssl
        libffi
        libxml2
        libxslt
    )

    info "Installing system dependencies..."
    if ! pkg install -y "${CORE_PKGS[@]}"; then
        die "Failed to install core packages: ${CORE_PKGS[*]}"
    fi

    info "Installing optional prebuilt packages..."
    for p in "${OPTIONAL_PKGS[@]}"; do
        if pkg install -y "$p" >/dev/null 2>&1; then
            ok "$p"
        else
            warn "$p is not available in your repo; skipping."
        fi
    done

    # -----------------------------------------------------------------------
    # Python packages
    # -----------------------------------------------------------------------
    # Do NOT run "pip install --upgrade pip" on Termux: the distro pip is
    # patched and upgrading it can break package installation.
    PIP=(python -m pip install --no-input --disable-pip-version-check)

    install_keystone_patched() {
        local tmp src tarball
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/edl-keystone.XXXXXX")" || return 1

        python -m pip download --no-deps --no-binary :all: -d "$tmp" keystone-engine || {
            rm -rf "$tmp"
            return 1
        }

        tarball="$(find "$tmp" -maxdepth 1 -name 'keystone-engine-*.tar.gz' | head -n 1)"
        if [[ -z "$tarball" ]]; then
            rm -rf "$tmp"
            return 1
        fi
        tar -xzf "$tarball" -C "$tmp" || { rm -rf "$tmp"; return 1; }

        src="$(find "$tmp" -maxdepth 1 -type d -name 'keystone-engine-*' | head -n 1)"
        if [[ -z "$src" ]]; then
            rm -rf "$tmp"
            return 1
        fi

        # CMake >= 4 no longer accepts "CMP0051 OLD"; drop that line.
        sed -i 's/cmake_policy(SET CMP0051 OLD)/# patched: CMP0051 OLD removed for CMake 4/' \
            "$src/src/CMakeLists.txt" "$src/src/llvm/CMakeLists.txt" 2>/dev/null || true

        CMAKE_POLICY_VERSION_MINIMUM=3.5 "${PIP[@]}" "$src"
        local rc=$?
        rm -rf "$tmp"
        return $rc
    }

    # Core modules imported by edl.py / edlclient.
    # NOTE: the code imports "Cryptodome", which is provided by pycryptodomex,
    #       NOT by pycryptodome (that one installs "Crypto").
    CORE_PY=(
        wheel
        pyusb
        pyserial
        docopt
        pycryptodomex
        colorama
        capstone
        qrcode
        requests
        passlib
        lxml
    )

    info "Installing Python packages..."
    if ! "${PIP[@]}" "${CORE_PY[@]}"; then
        die "Failed to install core Python packages."
    fi

    # paramiko/Exscript are only needed by the optional Tools/*.py helpers.
    # --no-deps prevents pip from trying to build cryptography from source;
    # the crypto dependencies come from the prebuilt Termux packages above.
    info "Installing optional Python packages (paramiko, Exscript)..."
    if ! "${PIP[@]}" --no-deps "paramiko>=4.0.0,<5" "Exscript>=2.6.32" future; then
        warn "Could not install paramiko/Exscript; only Tools/*.py helpers are affected."
    fi

    # keystone-engine is optional and broken with CMake >= 4.0 unless patched.
    if python -c "import keystone" >/dev/null 2>&1; then
        ok "keystone already installed"
    elif [[ "${EDL_INSTALL_KEYSTONE:-0}" == "1" ]]; then
        info "Building patched keystone-engine (optional, may take several minutes)..."
        if ! install_keystone_patched; then
            warn "keystone-engine build failed. -asm/-disasm will be unavailable."
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------
info "Verifying Python modules..."
MISSING=0
for mod in usb serial docopt Cryptodome colorama capstone qrcode requests passlib lxml; do
    if python -c "import $mod" >/dev/null 2>&1; then
        ok "$mod"
    else
        err "$mod (missing)"
        MISSING=1
    fi
done

for mod in keystone paramiko Exscript; do
    if python -c "import $mod" >/dev/null 2>&1; then
        ok "$mod (optional)"
    else
        warn "$mod not installed (optional)"
    fi
done

if [[ -e "$SCRIPT_DIR/Loaders" ]]; then
    ok "Loaders directory present"
else
    warn "Loaders is missing. Run: git submodule update --init --recursive"
fi

if command -v termux-usb >/dev/null 2>&1; then
    ok "termux-usb found"
    if termux-usb -l >/dev/null 2>&1; then
        ok "termux-usb can list USB devices"
    else
        warn "termux-usb -l failed. Install/open the Termux:API app and grant USB access."
    fi
else
    warn "termux-usb not found (install the 'termux-api' package and Termux:API app)."
fi

echo
if [[ $MISSING -ne 0 ]]; then
    err "Setup finished with missing core modules. Re-run the script and check the errors above."
    exit 1
fi

ok "Setup complete!"
echo
echo "  Usage:"
echo "    python edl.py <command>"
echo
echo "  First-time USB permission:"
echo "    1. Connect your device in EDL mode"
echo "    2. Run: termux-usb -l"
echo "    3. Run: termux-usb -r /dev/bus/usb/001/048   (use the path from step 2)"
echo "    4. Tap 'Grant' on the permission dialog"
echo
echo "  If you get storage permission errors, run:"
echo "    termux-setup-storage"
