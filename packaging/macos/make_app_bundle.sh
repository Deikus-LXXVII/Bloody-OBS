#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 3 ]]; then
    echo "usage: make_app_bundle.sh <out_dir> [app_bin] [servo_dylib]" >&2
    exit 2
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
plist_template="$script_dir/Info.plist.in"
out_dir="$1"
app_bin="${2:-}"
servo_dylib="${3:-}"
servo_name="libbloody_servo_bridge.dylib"
base_blood="$repo_root/crates/base/src/base.blood"
if [[ ! -f "$base_blood" ]]; then
    echo "error: missing APP_VERSION source file: $base_blood" >&2
    exit 1
fi
app_version="$(tr -d '\r' <"$base_blood" | sed -n 's/^pub const APP_VERSION: str = "\([^"]*\)"$/\1/p' | head -n 1)"
if [[ -z "$app_version" || ! "$app_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: could not read valid APP_VERSION from $base_blood" >&2
    exit 1
fi
version="${BOBS_VERSION:-$app_version}"

if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: BOBS_VERSION must match MAJOR.MINOR.PATCH, got: $version" >&2
    exit 2
fi

if [[ "$version" != "$app_version" ]]; then
    echo "error: version mismatch: requested $version, but APP_VERSION in $base_blood is $app_version" >&2
    exit 1
fi

for input in "$app_bin" "$servo_dylib"; do
    if [[ -n "$input" && ! -f "$input" ]]; then
        echo "error: missing input file: $input" >&2
        exit 1
    fi
done

if [[ -z "$app_bin" ]]; then
    build_dir="$(mktemp -d)"
    trap 'rm -rf "$build_dir"' EXIT
    app_bin="$build_dir/bloody-obs"
    export PATH="$HOME/.blood/bin:$PATH"
    minimum_macos="$(plutil -extract LSMinimumSystemVersion raw -o - "$plist_template")"
    (cd "$repo_root" && MACOSX_DEPLOYMENT_TARGET="$minimum_macos" blood build --opt s --lto full bobs.app.main -o "$app_bin")
fi

mkdir -p "$out_dir"
bundle="$(cd "$out_dir" && pwd)/Bloody-OBS.app"
contents="$bundle/Contents"

rm -rf "$bundle"
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$contents/Resources"
sed "s/@BOBS_VERSION@/$version/g" "$plist_template" >"$contents/Info.plist"
plutil -lint "$contents/Info.plist" >/dev/null
install -m 755 "$app_bin" "$contents/MacOS/bloody-obs"

if [[ -n "$servo_dylib" ]]; then
    install -m 755 "$servo_dylib" "$contents/Frameworks/$servo_name"
    ln -s "../Frameworks/$servo_name" "$contents/MacOS/$servo_name"
    install_name_tool -id "@rpath/$servo_name" "$contents/Frameworks/$servo_name"
    install_names="$(otool -D "$contents/Frameworks/$servo_name" | grep -v ':$' | sort -u)"
    if [[ "$install_names" != "@rpath/$servo_name" ]]; then
        echo "error: unexpected install name for $servo_name: $install_names" >&2
        exit 1
    fi
fi

codesign --force --deep -s - "$bundle"
codesign --verify --deep --strict "$bundle"

out_abs="$(cd "$out_dir" && pwd)"
zip_name="Bloody-OBS-${version}-macos-arm64.zip"
zip_path="$out_abs/$zip_name"
sha_path="${zip_path}.sha256"
rm -f "$zip_path" "$sha_path"
ditto -c -k --sequesterRsrc --keepParent "$bundle" "$zip_path"
zip_sha="$(shasum -a 256 "$zip_path" | awk '{ print $1 }')"
printf '%s  %s\n' "$zip_sha" "$zip_name" >"$sha_path"

size_bytes="$(find "$bundle" -type f -exec stat -f %z {} + | awk '{ total += $1 } END { print total }')"
echo "bundle=$bundle"
echo "zip=$zip_path"
echo "sha256=$sha_path"
echo "size_bytes=$size_bytes"
