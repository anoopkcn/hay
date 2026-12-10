#!/bin/sh
# Installs the latest release of hay, or replaces an older one:
#
#   curl -fsSL https://raw.githubusercontent.com/anoopkcn/hay/HEAD/install.sh | sh
#
# The binary goes to ~/.local/bin, or to the directory in HAY_INSTALL_DIR.

set -eu

fail() {
    printf 'install.sh: %s\n' "$1" >&2
    exit 1
}

# In a function that is called on the last line, so that a download of this
# script that was cut short runs nothing.
main() {
    dir="${HAY_INSTALL_DIR:-$HOME/.local/bin}"

    case "$(uname -s)" in
        Linux) os=linux ;;
        Darwin) os=macos ;;
        *) fail "no release for $(uname -s). Build hay from source instead." ;;
    esac
    case "$(uname -m)" in
        x86_64 | amd64) arch=x86_64 ;;
        aarch64 | arm64) arch=aarch64 ;;
        *) fail "no release for $(uname -m). Build hay from source instead." ;;
    esac

    archive="hay-$arch-$os.tar.gz"
    url="https://github.com/anoopkcn/hay/releases/latest/download/$archive"

    mkdir -p "$dir" || fail "cannot create $dir"
    # Stage in the destination directory so mv is a same-filesystem rename,
    # replacing the binary in one step even when /tmp is a separate filesystem.
    tmp=$(mktemp -d "$dir/.hay.XXXXXX") || fail "cannot create a temporary directory in $dir"
    trap 'rm -rf "$tmp"' EXIT
    # A signal exits, and the EXIT trap then removes the directory.
    trap 'exit 130' INT
    trap 'exit 143' TERM

    echo "Downloading $url"
    curl -fsSL -o "$tmp/$archive" "$url" || fail "cannot download $url"
    tar -xzf "$tmp/$archive" -C "$tmp" || fail "cannot unpack $archive"
    mv -f "$tmp/hay" "$dir/hay" || fail "cannot write $dir/hay"
    version=$("$dir/hay" version) || fail "$dir/hay does not run on this system"
    echo "Installed $version as $dir/hay"

    case ":$PATH:" in
        *":$dir:"*) ;;
        *) echo "$dir is not on your PATH. Add it in your shell's startup file." ;;
    esac
}

main
