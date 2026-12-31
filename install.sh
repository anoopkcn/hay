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

    case "${HAY_CPU:-baseline}" in
        baseline) ;;
        x86_64_v3)
            [ "$arch" = x86_64 ] || fail "x86_64_v3 requires an x86_64 machine"
            arch=x86_64_v3
            ;;
        *) fail "HAY_CPU must be baseline or x86_64_v3" ;;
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
    curl -fsSL -o "$tmp/SHA256SUMS" "${url%/*}/SHA256SUMS" || fail "cannot download SHA256SUMS"
    expected=$(awk -v file="$archive" '$2 == file { print $1 }' "$tmp/SHA256SUMS")
    if command -v sha256sum >/dev/null 2>&1; then
        actual=$(sha256sum < "$tmp/$archive")
    else
        actual=$(shasum -a 256 < "$tmp/$archive")
    fi
    [ "${actual%% *}" = "$expected" ] || fail "checksum mismatch for $archive"
    if [ "$arch" = x86_64_v3 ]; then
        tar -xzf "$tmp/$archive" -C "$tmp" hay hay-check-cpu || fail "cannot unpack $archive"
        "$tmp/hay-check-cpu" || fail "x86_64_v3 is unavailable on this system. Use HAY_CPU=baseline."
    else
        tar -xzf "$tmp/$archive" -C "$tmp" hay || fail "cannot unpack $archive"
    fi
    version=$("$tmp/hay" --version 2>/dev/null) ||
        version=$("$tmp/hay" version </dev/null) ||
        fail "the downloaded binary does not run on this system"
    case "$version" in
        "hay "[0-9]*) ;;
        *) fail "unexpected version output" ;;
    esac
    [ ! -d "$dir/hay" ] || fail "$dir/hay is a directory"
    mv -f "$tmp/hay" "$dir/hay" || fail "cannot write $dir/hay"
    echo "Installed $version as $dir/hay"

    case ":$PATH:" in
        *":$dir:"*) ;;
        *) echo "$dir is not on your PATH. Add it in your shell's startup file." ;;
    esac
}

main
