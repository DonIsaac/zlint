#!/usr/bin/env bash
set -euo pipefail

platform=$(uname -ms)

if [[ ${OS:-} = Windows_NT ]]; then
  if [[ $platform != MINGW64* ]]; then
    # powershell -c "irm zlint.sh/install.ps1|iex"
    # exit $?
    echo "zlint's install does not support Windows yet. Please download a copy of zlint here: https://github.com/DonIsaac/zlint/releases/latest"
    exit 1
  fi
fi

# Reset
Color_Off=''

# Regular Colors
Red=''
Green=''
Dim='' # White

# Bold
Bold_White=''
Bold_Green=''

if [[ -t 1 ]]; then
    # Reset
    Color_Off='\033[0m' # Text Reset

    # Regular Colors
    Red='\033[0;31m'   # Red
    Green='\033[0;32m' # Green
    Dim='\033[0;2m'    # White

    # Bold
    Bold_Green='\033[1;32m' # Bold Green
    Bold_White='\033[1m'    # Bold White
fi

error() {
    echo -e "${Red}error${Color_Off}:" "$@" >&2
    exit 1
}

info() {
    echo -e "${Dim}$@ ${Color_Off}"
}

info_bold() {
    echo -e "${Bold_White}$@ ${Color_Off}"
}

success() {
    echo -e "${Green}$@ ${Color_Off}"
}

case $platform in
'Darwin x86_64')
    target=macos-x86_64
    ;;
'Darwin arm64')
    target=macos-aarch64
    ;;
'Linux aarch64' | 'Linux arm64')
    target=linux-aarch64
    ;;
'Linux riscv64')
    target=linux-riscv64
    ;;
'Linux loongarch64')
    target=linux-loongarch64
    ;;
'MINGW64'*)
    target=windows-x86_64
    ;;
'Linux x86_64' | *)
    target=linux-x86_64
    ;;
esac

if [[ $target = macos-x86_64 ]]; then
    # Is this process running in Rosetta?
    # redirect stderr to devnull to avoid error message when not running in Rosetta
    if [[ $(sysctl -n sysctl.proc_translated 2>/dev/null) = 1 ]]; then
        target=macos-aarch64
        info "Your shell is running in Rosetta 2. Downloading zlint for $target instead"
    fi
fi

GITHUB=${GITHUB-"https://github.com"}
[[ $GITHUB = https://* ]] || error "GITHUB must start with https:// (got \"$GITHUB\")"
github_repo="$GITHUB/DonIsaac/zlint"

# Release metadata always comes from GitHub, even when downloading from a mirror.
api_url=https://api.github.com/repos/DonIsaac/zlint/releases
if [[ $# = 0 ]]; then
    zlint_uri=$github_repo/releases/latest/download/zlint-$target
    metadata_uri=$api_url/latest
else
    [[ $1 =~ ^[A-Za-z0-9._-]+$ ]] || error "Invalid version \"$1\""
    zlint_uri=$github_repo/releases/download/$1/zlint-$target
    metadata_uri=$api_url/tags/$1
fi

# Prints the sha256 hex digest of release asset $1, read from release JSON on stdin.
asset_digest() {
    if command -v jq >/dev/null 2>&1; then
        jq -r --arg want "$1" 'first(.assets[]? | select(.name == $want) | .digest // empty | select(startswith("sha256:"))) | ltrimstr("sha256:")' 2>/dev/null || true
        return
    fi
    awk -v want="$1" '
        BEGIN { RS = "\001" }
        {
            # in_assets: depth-3 objects are elements of the root "assets" array
            n = length($0); depth = 0; instr = 0; key = ""; rootkey = ""; in_assets = 0
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (instr) {
                    if (c == "\\") { s = s substr($0, i, 2); i++ }
                    else if (c == "\"") {
                        instr = 0
                        j = i + 1
                        while (substr($0, j, 1) ~ /[ \t\r\n]/) j++
                        if (substr($0, j, 1) == ":") { key = s; if (depth == 1) rootkey = s }
                        else if (in_assets && depth == 3 && key == "name") name = s
                        else if (in_assets && depth == 3 && key == "digest") dig = s
                    } else s = s c
                    continue
                }
                if (c == "\"") { instr = 1; s = "" }
                else if (c == "{" || c == "[") {
                    depth++
                    if (depth == 2) in_assets = (c == "[" && rootkey == "assets")
                    if (depth == 3) { name = ""; dig = "" }
                }
                else if (c == "}" || c == "]") {
                    if (in_assets && depth == 3 && name == want && dig ~ /^sha256:/) { print substr(dig, 8); exit }
                    depth--
                }
            }
        }
    '
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | cut -d ' ' -f 1
    else
        error "Neither sha256sum nor shasum is available to verify the download"
    fi
}

# macos/linux cross-compat mktemp
# https://unix.stackexchange.com/questions/30091/fix-or-alternative-for-mktemp-in-os-x
tmpdir=$(mktemp -d 2>/dev/null || mktemp -d -t 'zlint')
trap 'rm -rf "$tmpdir"' EXIT
install_dir=/usr/local/bin

metadata=$(curl --fail --silent --show-error --location -H 'Accept: application/vnd.github+json' "$metadata_uri") ||
    error "Failed to fetch release metadata from \"$metadata_uri\""
expected=$(asset_digest "zlint-$target" <<<"$metadata")
[[ $expected =~ ^[0-9a-fA-F]{64}$ ]] ||
    error "No valid sha256 digest found for zlint-$target in \"$metadata_uri\""

curl --fail --location --progress-bar --output "$tmpdir/zlint" "$zlint_uri" ||
    error "Failed to download zlint from \"$zlint_uri\""

actual=$(sha256_of "$tmpdir/zlint")
expected=$(tr 'A-F' 'a-f' <<<"$expected")
if [[ $actual != "$expected" ]]; then
    error "Checksum mismatch for zlint-$target: expected $expected, got $actual. Nothing was installed."
fi
chmod +x "$tmpdir/zlint"

# Check if user can write to install directory
if [[ ! -w $install_dir ]]; then
    info "Saving zlint to $install_dir. You will be prompted for your password."
    sudo mv "$tmpdir/zlint" "$install_dir"
    success "zlint installed to $install_dir/zlint" 
else 
    mv "$tmpdir/zlint" "$install_dir"
    success "zlint installed to $install_dir/zlint"
fi
