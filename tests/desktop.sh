#!/usr/bin/env bash
# Updates a real program on this machine through every case. Needs blood, openssl, curl and python.
#   tests/desktop.sh TARGET          BLOOD_TARGET sets another --target for the build
#   tests/desktop.sh TARGET build    only builds, into build/test
#   tests/desktop.sh TARGET run      only runs what `build` made, maybe on another machine
set -euo pipefail
cd "$(dirname "$0")/.."
target=$1 part=${2-all}
exe=; case "$target" in windows-*) exe=.exe ;; esac
python=$(command -v python3 || command -v python)
work=$PWD/build/test
if [ "$part" != run ]; then rm -rf "${PWD:?}/build/test"; fi
mkdir -p "$work/state" "$work/web"
main=tests/demo/main.blood
cp "$main" "$work/main.keep"
trap 'cp "$work/main.keep" "$main"; if [ -n "${server-}" ]; then kill "$server" 2>/dev/null || true; fi' EXIT

new_key() { openssl ecparam -name prime256v1 -genkey -noout -outform DER | openssl base64 -A; }
export OTA_ENV_FILE=$work/none OTA_APP=ota-demo OTA_VERSION=1 OTA_URL=http://127.0.0.1:8123 OTA_OUT=$work/web
if [ "$part" != run ]; then new_key > "$work/key"; fi # a throwaway key
OTA_PRIVATE_KEY=$(cat "$work/key"); export OTA_PRIVATE_KEY
state=$work/state
if command -v cygpath >/dev/null; then state=$(cygpath -w "$state"); fi

data=$work/state/ota-demo/ota

build() { # TEXT OUT
    bash ota.sh config "$target" tests/demo/settings.blood demo >/dev/null 2>&1
    # A full release from after all the updates below.
    if [ "$2" = newer ]; then sed -i.old 's/build: .*/build: 1999999998/' tests/demo/settings.blood; rm tests/demo/settings.blood.old; fi
    sed "s/TEXT: str = \".*\"/TEXT: str = \"$1\"/" "$work/main.keep" > "$main"
    blood build demo.main ${BLOOD_TARGET:+--target "$BLOOD_TARGET"} -o "$work/$2$exe"
}
publish() { sleep 1; bash ota.sh sign "$target" "$work/$1$exe" >/dev/null; }
count=0
expect() { # WHAT EXIT OUTPUT ARGS...
    local what=$1 code=$2 want=$3 got status=0; shift 3
    got=$(XDG_STATE_HOME=$state LOCALAPPDATA=$state "$work/app$exe" "$@" | tr -d '\r') || status=$?
    if [ "$got" != "$want" ] || [ "$status" != "$code" ]; then
        printf 'FAILED %s\n  want (%s) %s\n  got  (%s) %s\n' "$what" "$code" "$want" "$status" "$got"; exit 1
    fi
    count=$((count + 1)); echo "ok  $what"
}
line() { sed -i.old "$1s/.*/$2/" "$work/web/$target.txt"; rm "$work/web/$target.txt.old"; }

if [ "$part" != run ]; then
    build installed app; build second second; build third third; build broken broken; build installed newer
fi
if [ "$part" = build ]; then exit 0; fi
# The program must really be for this target, not for the machine that built it.
"$python" - "$work/app$exe" "$target" "${BLOOD_TARGET-}" <<'END'
import sys
path, target, build = sys.argv[1:]
data = open(path, 'rb').read()
if data[:4] == b'\x7fELF':
    kind = {62: 'linux-x64', 183: 'linux-arm64'}[int.from_bytes(data[18:20], 'little')]
elif data[:4] == b'\xcf\xfa\xed\xfe':
    kind = {0x01000007: 'macos-x64', 0x0100000c: 'macos-arm64'}[int.from_bytes(data[4:8], 'little')]
else:
    at = int.from_bytes(data[60:64], 'little')
    kind = {0x8664: 'windows-x64', 0xaa64: 'windows-arm64'}[int.from_bytes(data[at + 4:at + 6], 'little')]
musl = 'musl' in build
if kind != target or (musl and b'ld-linux' in data):
    sys.exit(f'FAILED: built {kind}, wanted {target} {build}')
print(f'ok  the program is built for {kind}' + (' without glibc' if musl else ''))
END
"$python" -m http.server 8123 --bind 127.0.0.1 --directory "$work/web" >/dev/null 2>&1 & server=$!
sleep 2

expect "runs without any update" 0 "installed 0"
expect "a missing file is not fatal" 0 "installed 1
failed: download failed: $(curl -q -fsS "$OTA_URL/$target.txt" 2>&1 || true)" check

publish second; printf x >> "$(ls "$work/web/$target"-*)"
expect "refuses a changed program" 0 "installed 1
failed: wrong hash" check
rm "$work/web/$target"-*; publish second; line 5 1999999999
expect "refuses a changed description" 0 "installed 1
failed: wrong signature" check
rm "$work/web/$target"-*; OTA_PRIVATE_KEY=$(new_key) publish second
expect "refuses another key" 0 "installed 1
failed: wrong signature" check
rm "$work/web/$target"-*; OTA_APP=other publish second
expect "ignores another app" 0 "installed 1
up to date" check
rm "$work/web/$target"-*; OTA_VERSION=2 publish second
expect "ignores another app version" 0 "installed 1
up to date" check
[ ! -e "$data/current" ] || { echo "FAILED: something was stored"; exit 1; }

rm "$work/web/$target"-*; publish second
expect "takes a good update" 0 "installed 1
ready" check
expect "runs it, with its arguments" 0 "second 2" "a b" 'c"d'
expect "keeps the exit code" 3 "second 1" fail
expect "a good update survives failures" 3 "second 1" fail
expect "still runs after failures" 0 "second 1
up to date" check
expect "waits an hour between checks" 0 "second 1
too soon" hourly

cp "$work/web/$target.txt" "$work/older.txt"
rm "$work/web/$target"-*; publish third
expect "updates an update" 0 "second 1
ready" check
expect "runs the newest" 0 "third 0"
cp "$work/web/$target.txt" "$work/newer.txt"; cp "$work/older.txt" "$work/web/$target.txt"
expect "refuses a downgrade" 0 "third 1
up to date" check

rm "$work/web/$target"-*; publish broken
expect "takes the broken update" 0 "third 1
ready" check
expect "first crash" 70 ""
expect "second crash" 70 ""
expect "goes back to the installed program" 0 "installed 0"
expect "does not take the broken one again" 0 "installed 1
up to date" check

rm "$work/web/$target"-*; publish second
expect "takes the next good update" 0 "installed 1
ready" check
expect "healthy counts before the exit" 3 "second 2" healthy fail
expect "so failures do not drop it" 3 "second 1" fail
expect "nor a third one" 3 "second 1" fail
printf x >> "$(ls "$data/$target"-*)"
expect "refuses a program damaged on disk" 0 "installed 0"

rm "$work/web/$target"-*; publish third
expect "recovers with another update" 0 "installed 1
ready" check
kill "$server"; wait "$server" 2>/dev/null || true; server=
expect "works offline" 0 "third 0"
cp "$work/newer$exe" "$work/app$exe"
expect "a newer full release wins" 0 "installed 0"
echo "$count checks passed on $target"
