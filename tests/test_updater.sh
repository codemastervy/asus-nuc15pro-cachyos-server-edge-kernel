#!/usr/bin/env bash
# Tests the download and check steps of scripts/nuc15pro-kernel-updater.sh with a made-up release.
# apt, dpkg and curl are stand-ins, the folders are temporary, and every run stops at or before "dpkg -i",
# so nothing on this computer is installed or changed.
# Usage: bash tests/test_updater.sh   (needs jq)
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2

WORK=$(mktemp -d) || exit 2
trap 'rm -rf "$WORK"' EXIT
FAILED=0

mkdir -p "$WORK/bin"
cat > "$WORK/bin/apt-get" <<'S'
#!/bin/sh
exit 0
S
cat > "$WORK/bin/dpkg" <<'S'
#!/bin/sh
case "$1" in
  --info) printf ' Package: x\n Version: 1\n Architecture: %s\n' "$FAKE_ARCH" ;;
  -i) shift; echo "INSTALL $*"; exit 99 ;;
esac
S
cat > "$WORK/bin/curl" <<'S'
#!/bin/sh
for url; do :; done
case "$url" in
  https://api.github.com/*) echo "ASKED $url" >&2; cat "$RELEASE/list.json" ;;
  *) cp "$RELEASE/files/${url##*/}" . ;;
esac
S
for tool in dpkg-deb update-grub update-initramfs systemctl sysctl reboot grub-set-default; do
  printf '#!/bin/sh\necho "MUST NOT RUN %s"; exit 98\n' "$tool" > "$WORK/bin/$tool"
done
chmod +x "$WORK/bin/"*

# The script's fixed folders are swapped for temporary ones; everything else is the real script.
sed -e "s#\"/var/lib/#\"$WORK/root/lib/#; s#\"/var/log/#\"$WORK/root/log/#; s#\"/run/#\"$WORK/root/run/#" \
  scripts/nuc15pro-kernel-updater.sh > "$WORK/updater.sh"
if grep -E '^(STATE_DIR|LOG_DIR|LOCK_FILE)=' "$WORK/updater.sh" | grep -v "$WORK/root/" ; then
  echo "FAIL  the script's folders have moved: update this test"; exit 1
fi

# release: makes a good release, then runs the given command inside its folder to spoil it.
run() {
  export RELEASE="$WORK/release" FAKE_ARCH="${ARCH_IN:-amd64}"
  rm -rf "$RELEASE" "${WORK:?}/root" && mkdir -p "$RELEASE/files" "$WORK/root/run"
  local v="7.0.10-cachyos-edge-nuc15pro-servermax"
  (
    cd "$RELEASE/files" || exit
    for f in "linux-image-${v}_1_amd64.deb" "linux-headers-${v}_1_amd64.deb" "linux-libc-dev_1_amd64.deb"; do echo "$f" > "$f"; done
    sha256sum -- *.deb > SHA256SUMS
    eval "${1:-true}"
    for f in *; do echo "$f"; done | jq -Rn '[{tag_name: "v7.0.10-cachyos-test", assets: [inputs | {name: ., browser_download_url: ("https://example.invalid/" + .)}]}]'
  ) > "$RELEASE/list.json"
  OUT=$(PATH="$WORK/bin:$PATH" bash "$WORK/updater.sh" 2>&1)
  CODE=$?
}

check() {
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what (exit $CODE)"; echo "$OUT" | sed 's/^/        /'; FAILED=1; fi
}
says() { grep -qF -- "$1" <<< "$OUT"; }
stopped() { [ "$CODE" != 0 ] && [ "$CODE" != 99 ] && ! says "INSTALL" && ! says "MUST NOT RUN"; }

run
check "a good release reaches the install step" [ "$CODE" = 99 ]
check "with all three packages" [ "$(grep '^INSTALL' <<< "$OUT" | grep -o '\.deb' | wc -l)" = 3 ]
check "and is downloaded where only root can write" [ "$(stat -c %a "$WORK/root/lib/nuc15pro-kernel-updater/work")" = 700 ]

run 'echo changed >> linux-image-*.deb'
check "a changed package is not installed" stopped

run 'sed -i "s/^......../00000000/" SHA256SUMS'
check "wrong checksums stop it" stopped

run 'rm SHA256SUMS'
check "a release without checksums is refused" stopped
check "and says so" says "no SHA256SUMS asset"

run 'rm linux-image-*.deb'
check "a release without a kernel is refused" stopped

ARCH_IN=arm64 run
check "packages for another processor are refused" stopped

run 'echo x > evil.sh; echo x > notes.deb'
check "other files in a release are not downloaded" [ ! -e "$WORK/root/lib/nuc15pro-kernel-updater/work/assets/evil.sh" ]

exit "$FAILED"
