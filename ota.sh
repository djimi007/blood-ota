#!/usr/bin/env bash
# Prepares and signs over-the-air updates. Needs openssl. Run it from your app's folder.
#   ota.sh key                                    make your signing key and store it in .env
#   ota.sh config android ASSETS_DIR              write the app's settings; run before each app build
#   ota.sh config TARGET FILE.blood NAMESPACE     the same for a desktop app
#   ota.sh config web FILE.js                     the same for a web app
#   ota.sh sign TARGET FILE                       sign a new build as an update to upload
# TARGET: android-arm64 linux-x64 linux-arm64 macos-arm64 macos-x64 windows-x64 windows-arm64 web
# Settings come from the environment, then from .env (or the file named by OTA_ENV_FILE). See .env.example.
set -euo pipefail
umask 022
env_file=${OTA_ENV_FILE:-.env}
here=$(cd "$(dirname "$0")" && pwd)

fail() { echo "ota.sh: $1" >&2; exit 1; }

# The file is read as plain NAME=value lines, never run as code.
load_env() {
    [ -f "$env_file" ] || return 0
    local line name value
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        [[ $line =~ ^(OTA_[A-Z_]+)=(.*)$ ]] || continue
        name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        if [[ $value =~ ^\"(.*)\"$ || $value =~ ^\'(.*)\'$ ]]; then value=${BASH_REMATCH[1]}; fi
        if [ -z "${!name+set}" ]; then printf -v "$name" '%s' "$value"; fi
    done < "$env_file"
}

need() {
    local name
    for name; do [ -n "${!name-}" ] || fail "$name is not set. Set it in $env_file or the environment."; done
}

# openssl wants the key in a file. Keep it private, and only for as long as this script runs.
open_key() {
    need OTA_PRIVATE_KEY
    work=$(mktemp -d)
    trap 'rm -f "$work/key.der"; rmdir "$work"' EXIT
    (umask 077; printf '%s' "$OTA_PRIVATE_KEY" | openssl base64 -d -A > "$work/key.der")
    key_path=$work/key.der
    # A Windows openssl does not know Git Bash's /tmp.
    if command -v cygpath >/dev/null; then key_path=$(cygpath -m "$key_path"); fi
    public=$(openssl ec -inform DER -in "$key_path" -pubout -outform DER 2>/dev/null | openssl base64 -A) || public=
    # The fixed start of every P-256 public key, so no other kind of key gets into an app.
    [[ $public == MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE* ]] || fail "OTA_PRIVATE_KEY is not a valid P-256 key."
}

make_key() {
    [ -z "${OTA_PRIVATE_KEY-}" ] || fail "OTA_PRIVATE_KEY is already set. Apps in use accept only that key."
    local key line found=
    key=$(openssl ecparam -name prime256v1 -genkey -noout -outform DER | openssl base64 -A)
    [ -n "$key" ] || fail "openssl made no key."
    [ -f "$env_file" ] || (umask 077; cp "$here/.env.example" "$env_file")
    local lines=()
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ $line == OTA_PRIVATE_KEY=* ]]; then line="OTA_PRIVATE_KEY=$key" found=1; fi
        lines+=("$line")
    done < "$env_file"
    [ -n "$found" ] || lines+=("OTA_PRIVATE_KEY=$key")
    printf '%s\n' "${lines[@]}" > "$env_file"
    chmod 600 "$env_file"
    echo "Stored a new key in $env_file. Back that file up and never commit it."
    if git rev-parse --git-dir >/dev/null 2>&1 && ! git check-ignore -q "$env_file"; then
        echo "WARNING: git does not ignore $env_file. Add it to .gitignore now." >&2
    fi
}

known_target() {
    case "$1" in
    android-arm64) extension=.so ;;
    linux-x64 | linux-arm64 | macos-arm64 | macos-x64) extension= ;;
    windows-x64 | windows-arm64) extension=.exe ;;
    web) extension=.wasm ;;
    *) fail "unknown target '$1'" ;;
    esac
}

# These values end up inside source files and signed lines, so allow only plain characters.
check_settings() {
    need OTA_APP OTA_VERSION
    [[ $OTA_APP =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "OTA_APP may only hold letters, digits, dots, - and _."
    [[ $OTA_VERSION =~ ^[1-9][0-9]{0,8}$ ]] || fail "OTA_VERSION must be a whole number from 1 to 999999999."
    [[ $OTA_URL =~ ^[A-Za-z0-9:/._~%-]*$ ]] || fail "OTA_URL has characters that are not allowed."
}

# Only the public half of the key goes into the app.
write_config() {
    local target=$1 out=$2 namespace=${3-} build
    check_settings
    open_key
    build=$(date +%s)
    OTA_URL=${OTA_URL%/}
    case "$target" in
    android)
        mkdir -p "$out"
        out=$out/ota.properties
        printf 'url=%s\nkey=%s\nbuild=%s\n' "$OTA_URL" "$public" "$build" > "$out"
        ;;
    web)
        printf 'export default { app: "%s", version: %s, build: %s, url: "%s", key: "%s" }\n' \
            "$OTA_APP" "$OTA_VERSION" "$build" "$OTA_URL" "$public" > "$out"
        ;;
    *)
        known_target "$target"
        [[ $namespace =~ ^[a-z_][A-Za-z0-9_.]*$ ]] || fail "give the Blood namespace of $out"
        cat > "$out" <<END
/// Written by ota.sh before each build.
namespace $namespace

fn ota_settings() -> ota.Settings {
    ota.Settings {
        target: "$target"
        app: "$OTA_APP"
        version: $OTA_VERSION
        build: $build
        url: "$OTA_URL"
        key: "$public"
    }
}
END
        ;;
    esac
    echo "Wrote $out"
    case "$OTA_URL" in
    '') echo "OTA_URL is empty, so updates are off." ;;
    https://*) ;;
    *) echo "WARNING: OTA_URL is not HTTPS. Use it for local tests only." >&2 ;;
    esac
}

sign_update() {
    local target=$1 file=$2 build name hash text signature
    known_target "$target"
    need OTA_OUT
    check_settings
    [ -f "$file" ] || fail "$file does not exist. Build it first."
    open_key
    build=$(date +%s)
    name=$target-$build$extension
    mkdir -p "$OTA_OUT"
    cp "$file" "$OTA_OUT/$name"
    hash=$(openssl dgst -sha256 -r < "$OTA_OUT/$name" | cut -d' ' -f1)
    text=$(printf '%s\n' blood-ota-1 "$target" "$OTA_APP" "$OTA_VERSION" "$build" "$hash")
    signature=$(printf '%s\n' "$text" | openssl dgst -sha256 -keyform DER -sign "$key_path" | openssl base64 -A)
    printf '%s\n%s\n' "$text" "$signature" > "$OTA_OUT/$target.txt"
    echo "Signed $name. Upload it to OTA_URL first, then $target.txt."
}

load_env
: "${OTA_URL=}"
case "${1-}:$#" in
key:1) make_key ;;
config:3 | config:4) write_config "$2" "$3" "${4-}" ;;
sign:3) sign_update "$2" "$3" ;;
*) sed -n '3,8s/^# *//p' "$0" >&2; exit 2 ;;
esac
