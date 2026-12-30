#!/usr/bin/env bash
# Checks that ota.sh looks after the key and refuses bad settings.
set -euo pipefail
ota=$(cd "$(dirname "$0")/.." && pwd)/ota.sh
work=$(mktemp -d); trap 'rm -rf "${work:?}"' EXIT
cd "$work"; git init -q .
unset OTA_PRIVATE_KEY OTA_URL OTA_APP OTA_VERSION OTA_OUT OTA_ENV_FILE
ok() { echo "ok  $1"; }
die() { echo "FAILED $1"; exit 1; }
refuses() { local what=$1; shift; if "$@" >out 2>&1; then die "$what"; fi; ok "$what"; }

echo hello > app
refuses "no key" env OTA_APP=a OTA_VERSION=1 OTA_OUT=o bash "$ota" sign linux-x64 app
bash "$ota" key >out 2>&1; grep -q WARNING out || die "warns when git would commit .env"; ok "warns when git would commit .env"
key=$(sed -n 's/^OTA_PRIVATE_KEY=//p' .env)
[ -n "$key" ] || die "stores the key"; ok "stores the key"
if grep -qF "$key" out; then die "does not print the key"; fi; ok "does not print the key"
refuses "never replaces a key" bash "$ota" key
[ "$key" = "$(sed -n 's/^OTA_PRIVATE_KEY=//p' .env)" ] || die "the key is unchanged"; ok "the key is unchanged"
echo .env > .gitignore; git add -A; if git ls-files | grep -qx .env; then die "git ignores .env"; fi; ok "git ignores .env"

bash "$ota" config android assets >out 2>&1; bash "$ota" config linux-x64 s.blood app >>out 2>&1
bash "$ota" config web c.js >>out 2>&1; bash "$ota" sign linux-x64 app >>out 2>&1
if grep -rqF "$key" out assets s.blood c.js build; then die "no file for the app holds the private key"; fi; ok "no file for the app holds the private key"
printf 'OTA_APP="quoted.app"\r\nOTA_VERSION=7\r\nOTA_OUT=o2\r\nOTA_URL=$(touch pwned)\r\n' > crlf.env
refuses "does not accept code in settings" env OTA_ENV_FILE=crlf.env OTA_PRIVATE_KEY="$key" bash "$ota" sign linux-x64 app
[ ! -e pwned ] || die "never runs the settings file"; ok "never runs the settings file"
OTA_ENV_FILE=crlf.env OTA_URL=https://x OTA_PRIVATE_KEY="$key" bash "$ota" sign linux-x64 app >out
[ "$(sed -n 3,4p o2/linux-x64.txt | tr '\n' ' ')" = "quoted.app 7 " ] || die "reads quotes and Windows line ends"; ok "reads quotes and Windows line ends"
other=$(openssl ecparam -name secp384r1 -genkey -noout -outform DER | openssl base64 -A)
refuses "another kind of key" env OTA_PRIVATE_KEY="$other" bash "$ota" sign linux-x64 app
refuses "a damaged key" env OTA_PRIVATE_KEY=abcd bash "$ota" sign linux-x64 app
refuses "an unknown target" bash "$ota" sign ios-arm64 app
refuses "a missing file" bash "$ota" sign linux-x64 nothing
refuses "a version of 0" env OTA_VERSION=0 bash "$ota" sign linux-x64 app
MSYS_NO_PATHCONV=1 bash "$ota" sign linux-x64 app >out || die "works with MSYS_NO_PATHCONV"; ok "works with MSYS_NO_PATHCONV"
echo "all passed"
