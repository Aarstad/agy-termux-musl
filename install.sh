#!/data/data/com.termux/files/usr/bin/bash
# Patch Google's Antigravity CLI to run natively in Termux, without glibc.
#
#   ./install.sh                 fetch and patch the pinned default version
#                                (agy-update follows the latest release instead)
#   ./install.sh --version 1.5.18 pin a version
#   ./install.sh --keep-download keep the downloaded tarball
#   ./install.sh --from-binary F patch F instead of downloading (agy-update and
#                                the wrapper's self-repair use this)
#
# Nothing here redistributes Google's binary: this downloads their published
# release, applies about 60 bytes of patches, and builds a small shim beside it. The
# musl loader it links against is vendored in lib/ (see lib/README.md).
#
# Not "#!/usr/bin/env bash": Android has no /usr/bin/env.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LIBDIR="$HERE/lib"
VERSION=1.5.18
KEEP=0
FROM_BINARY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --version) shift; VERSION="${1:?--version needs a value}" ;;
    --from-binary) shift; FROM_BINARY="${1:?--from-binary needs a path}" ;;
    --keep-download) KEEP=1 ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "install.sh: unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1m==>\033[0m warning: %s\n' "$*" >&2; }
die()  { echo "install.sh: $*" >&2; exit 1; }

# --- preflight ---------------------------------------------------------------
[ "$(uname -m)" = "aarch64" ] || die "this targets aarch64; found $(uname -m)"
command -v curl    >/dev/null || die "curl is required (pkg install curl)"
command -v tar     >/dev/null || die "tar is required"
command -v cc      >/dev/null || die "a compiler is required (pkg install clang)"
command -v python3 >/dev/null || die "python3 is required (pkg install python)"

: "${PREFIX:=/data/data/com.termux/files/usr}"
LOADER="$LIBDIR/ld-musl-aarch64.so.1"
[ -f "$LOADER" ] || die "no musl loader at $LOADER (is this a full checkout?)"
chmod +x "$LOADER"



# --- fetch -------------------------------------------------------------------
ASSET="agy_cli_linux_arm64.tar.gz"
URL="https://github.com/google-antigravity/antigravity-cli/releases/download/$VERSION/$ASSET"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

if [ -n "$FROM_BINARY" ]; then
  if [ ! -f "$FROM_BINARY" ]; then die "no such file: $FROM_BINARY"; fi
  say "using the binary given with --from-binary"
  cp "$FROM_BINARY" "$tmp/antigravity"
elif [ -f "$HERE/$ASSET" ]; then
  say "using the tarball already here"
  cp "$HERE/$ASSET" "$tmp/$ASSET"
else
  say "fetching Antigravity CLI $VERSION — about 58MB"
  curl -fsSL --retry 3 -o "$tmp/$ASSET" "$URL" \
    || die "could not download $URL"
  [ "$KEEP" = 1 ] && cp "$tmp/$ASSET" "$HERE/$ASSET"
fi

if [ -z "$FROM_BINARY" ]; then
  tar xzf "$tmp/$ASSET" -C "$tmp" || die "could not extract $ASSET"
fi
[ -f "$tmp/antigravity" ] || die "no 'antigravity' binary to patch"

# --- patch -------------------------------------------------------------------
# Three fixes -- the google_find_phdr load bias, the glibc TCB read, and the
# seccomp-blocked faccessat2 -- in place, file size unchanged. 1.5.18 takes 15
# instructions (60 bytes): nine in agy itself, six in the ripgrep it embeds.
# 1.2.x takes 16, the extra one in its embedded webm_encoder. See FINDINGS.md,
# and antigravity-cli#1075 and #1079 upstream.
#
# TCMalloc's 48-bit VA assumption is not patched: on 1.2.x and 1.5.18 the
# allocator is never reached (FINDINGS.md), and the verify step below is the
# safety net if a future release changes that.
say "applying the binary patches"
# Build the binary and its shim side by side in a staging directory, and move
# them into place only once the result has been proven to run: overwriting
# agy.bin in place fails with ETXTBSY if a copy is still running, and building
# the shim straight into lib/ would break the installed agy if the new build
# then failed. The staging directory is inside $HERE so the moves are renames.
STAGE="$HERE/.agy.stage.$$"
NEW="$STAGE/agy.bin"
trap 'rm -rf "$tmp" "$STAGE"' EXIT
mkdir -p "$STAGE/lib"
cp "$tmp/antigravity" "$NEW"
chmod +x "$NEW"

python3 "$HERE/patch.py" "$NEW" || die "patching failed"

# --- musl linkage ------------------------------------------------------------
say "repointing the interpreter at musl"
command -v patchelf >/dev/null || pkg install -y patchelf >/dev/null 2>&1 \
  || die "patchelf is required (pkg install patchelf)"

patchelf --set-interpreter "$LOADER" "$NEW"
for n in libresolv.so.2 libpthread.so.0 libm.so.6 libdl.so.2 librt.so.1; do
  patchelf --remove-needed "$n" "$NEW" 2>/dev/null || true
done
patchelf --replace-needed libc.so.6 libc.musl-aarch64.so.1 "$NEW"
# The shim lives in lib/ next to the binary; $ORIGIN makes the binary find it
# on its own, so nothing needs LD_LIBRARY_PATH to run agy.bin.
patchelf --set-rpath '$ORIGIN/lib' "$NEW"

# --- shim --------------------------------------------------------------------
# Eleven glibc-only symbols musl does not provide. Built against the musl
# loader, not bionic: a normal build links to bionic and dies on
# __register_atfork. -fno-emulated-tls because Termux's clang targets Android,
# which defaults to emutls, and musl has no __emutls_get_address.
say "building the compatibility shim"
cc -shared -fPIC -O2 -fno-emulated-tls -nostdlib -o "$STAGE/lib/libagyshim.so" "$HERE/shim.c" "$LOADER" \
  || die "could not build the shim"
patchelf --add-needed libagyshim.so "$NEW"

# --- verify ------------------------------------------------------------------
# Run the patched binary before it replaces agy.bin, so a build that cannot
# start is never installed. The wrapper's self-repair drives straight through
# here too.
#
# $NEW is run directly rather than through the agy wrapper: the wrapper would
# test whatever agy.bin is right now, which is the binary being replaced. No
# LD_LIBRARY_PATH: the rpath set above has to be enough, and this proves it --
# $ORIGIN/lib is $STAGE/lib here, so it is the new shim that gets tested.
say "checking that the patched binary runs"
v="$(env -u LD_PRELOAD "$NEW" --version 2>&1 || true)"
case "$v" in
  *[0-9].[0-9]*) ;;
  *) die "the patched binary did not report a version (said: ${v:-nothing})

  agy.bin and lib/libagyshim.so were left exactly as they were.

  Please open an issue with the output above and your Android version:
    https://github.com/Aarstad/agy-termux-musl/issues
  If you have a binary that is known to run here, install that one instead
  with: ./install.sh --from-binary <path>" ;;
esac

# --- install -----------------------------------------------------------------
# Shim first: a new shim only adds symbols, so the old agy.bin still runs
# against it if the second move fails.
mkdir -p "$LIBDIR"
mv -f "$STAGE/lib/libagyshim.so" "$LIBDIR/libagyshim.so" || die "could not install the shim"
mv -f "$NEW" "$HERE/agy.bin" || die "could not install agy.bin (is a copy running?)"
say "installed: agy $v"

# --- proxy -------------------------------------------------------------------
# musl resolves through /etc/resolv.conf, which Android does not have, so DNS
# inside the process hangs. This proxy runs on the bionic side, where it works.
if [ -f "$HERE/termux-http-proxy.c" ]; then
  say "building the proxy"
  cc -O2 -o "$HERE/termux-http-proxy" "$HERE/termux-http-proxy.c" || die "could not build the proxy"
  rm -f "$HERE/dns-proxy" # Its name before the rename
fi

rm -rf "$tmp" "$STAGE"; trap - EXIT

echo
echo "  run it with:   $HERE/agy"
echo "  on your PATH:  ln -sf $HERE/agy ~/.local/bin/agy"
echo "  log in:        agy       (then follow the browser prompts)"
