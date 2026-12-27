#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "usage: make_installer.sh <out_dir> <bundle_dir> [version]" >&2
    exit 2
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
base_blood="$repo_root/crates/base/src/base.blood"
assets_dir="$script_dir/assets"
nsi_script="$script_dir/installer.nsi"
manifest_src="$script_dir/bloody-obs.manifest"
out_dir="$1"
bundle_dir="$2"
if [[ ! -f "$base_blood" ]]; then
    echo "error: missing APP_VERSION source file: $base_blood" >&2
    exit 1
fi
app_version="$(tr -d '\r' <"$base_blood" | sed -n 's/^pub const APP_VERSION: str = "\([^"]*\)"$/\1/p' | head -n 1)"
if [[ -z "$app_version" || ! "$app_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: could not read valid APP_VERSION from $base_blood" >&2
    exit 1
fi
requested_env="${BOBS_VERSION:-}"
requested_arg="${3:-}"
if [[ -n "$requested_env" && "$requested_env" != "$app_version" ]]; then
    echo "error: version mismatch: BOBS_VERSION=$requested_env, but APP_VERSION in $base_blood is $app_version" >&2
    exit 1
fi
if [[ -n "$requested_arg" && "$requested_arg" != "$app_version" ]]; then
    echo "error: version mismatch: requested $requested_arg, but APP_VERSION in $base_blood is $app_version" >&2
    exit 1
fi
version="${requested_arg:-${requested_env:-$app_version}}"

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: version must match MAJOR.MINOR.PATCH, got: $version" >&2
    exit 2
fi

if [[ ! -d "$bundle_dir" ]]; then
    echo "error: missing bundle directory: $bundle_dir" >&2
    exit 1
fi

if [[ ! -f "$bundle_dir/bloody-obs.exe" ]]; then
    echo "error: missing bloody-obs.exe in $bundle_dir" >&2
    exit 1
fi

for asset in bloody-obs.ico wizard_welcome.bmp wizard_header.bmp; do
    if [[ ! -f "$assets_dir/$asset" ]]; then
        echo "error: missing installer asset: $assets_dir/$asset" >&2
        exit 1
    fi
done

makensis_bin="$(command -v makensis || true)"
if [[ -z "$makensis_bin" && -x /opt/homebrew/bin/makensis ]]; then
    makensis_bin="/opt/homebrew/bin/makensis"
fi
if [[ -z "$makensis_bin" ]]; then
    echo "error: makensis not found; install NSIS (brew install makensis)" >&2
    exit 1
fi

stage_dir="$(mktemp -d)"
trap 'rm -rf "$stage_dir"' EXIT

cp "$bundle_dir/bloody-obs.exe" "$stage_dir/bloody-obs.exe"
if [[ -f "$bundle_dir/bloody-obs.exe.manifest" ]]; then
    cp "$bundle_dir/bloody-obs.exe.manifest" "$stage_dir/bloody-obs.exe.manifest"
else
    cp "$manifest_src" "$stage_dir/bloody-obs.exe.manifest"
fi

servo_included=false
if [[ -f "$bundle_dir/bloody_servo_bridge.dll" ]]; then
    cp "$bundle_dir/bloody_servo_bridge.dll" "$stage_dir/bloody_servo_bridge.dll"
    servo_included=true
fi

vcam_included=false
extra_plugins=()
if [[ -d "$bundle_dir/plugins" ]]; then
    mkdir -p "$stage_dir/plugins"
    shopt -s nullglob nocaseglob
    for dll in "$bundle_dir/plugins"/*.dll; do
        base="$(basename "$dll")"
        lower="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"
        if [[ "$lower" == "bloody_vcam_dshow.dll" ]]; then
            cp "$dll" "$stage_dir/plugins/bloody_vcam_dshow.dll"
            vcam_included=true
        else
            if [[ ! "$lower" =~ ^[a-z0-9._-]+\.dll$ ]]; then
                echo "error: unsupported plugin file name for installer: $base" >&2
                exit 1
            fi
            cp "$dll" "$stage_dir/plugins/$base"
            extra_plugins+=("$base")
        fi
    done
    shopt -u nullglob nocaseglob
fi

if [[ "$vcam_included" == "false" ]]; then
    echo "warning: plugins/bloody_vcam_dshow.dll is not in the bundle; installer will omit Virtual Camera." >&2
fi

if [[ ${#extra_plugins[@]} -gt 0 ]]; then
    install_nsh="$stage_dir/extra_plugins_install.nsh"
    uninstall_nsh="$stage_dir/extra_plugins_uninstall.nsh"
    printf 'SetOutPath "$INSTDIR\\plugins"\n' >"$install_nsh"
    : >"$uninstall_nsh"
    for plugin_name in "${extra_plugins[@]}"; do
        printf 'File "${STAGE_DIR}\\plugins\\%s"\n' "$plugin_name" >>"$install_nsh"
        printf 'Delete "$INSTDIR\\plugins\\%s"\n' "$plugin_name" >>"$uninstall_nsh"
    done
    printf 'SetOutPath "$INSTDIR"\n' >>"$install_nsh"
fi

mkdir -p "$out_dir"
resolved_out_dir="$(cd "$out_dir" && pwd)"
installer_name="Bloody-OBS-Setup-${version}-x64.exe"
out_file="$resolved_out_dir/$installer_name"

"$makensis_bin" \
    -INPUTCHARSET UTF8 \
    -WX \
    -V3 \
    "-DAPP_VERSION=$version" \
    "-DSTAGE_DIR=$stage_dir" \
    "-DOUT_FILE=$out_file" \
    "-DASSETS_DIR=$assets_dir" \
    "$nsi_script"

if command -v shasum >/dev/null 2>&1; then
    sha256="$(shasum -a 256 "$out_file" | awk '{ print $1 }')"
else
    sha256="$(sha256sum "$out_file" | awk '{ print $1 }')"
fi
sha_file="${out_file}.sha256"
printf '%s  %s\n' "$sha256" "$installer_name" >"$sha_file"

if stat -f %z "$out_file" >/dev/null 2>&1; then
    size_bytes="$(stat -f %z "$out_file")"
else
    size_bytes="$(stat -c %s "$out_file")"
fi

echo "installer=$out_file"
echo "size_bytes=$size_bytes"
echo "sha256=$sha256"
echo "sha256_file=$sha_file"
echo "vcam_included=$vcam_included"
echo "servo_included=$servo_included"
