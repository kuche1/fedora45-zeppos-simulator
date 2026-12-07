#!/usr/bin/env bash
# deb2rpm.sh - convert a .deb into an installable .rpm for Fedora/RHEL.
#
# Uses alien to unpack the .deb and generate a spec, then fixes the problems
# alien's output usually has on Fedora:
#   * %dir entries for system directories (/, /usr, /opt, icon dirs, ...)
#     that conflict with the 'filesystem' and other packages on install
#   * file ownership taken from the (non-root) build user -> forces root:root
#   * maintainer scripts wrapped in a uuencoded perl blob (needs perl at
#     install time) -> the original scripts are embedded as-is instead
#   * empty Summary (rpmbuild refuses it), bogus License / Distribution
#   * Debian dependency names are dropped by alien -> translated to Fedora
#     names via the table below (unknown ones are reported and skipped)
#   * rpm's auto-requires/provides scan bundled .so files (Electron apps ship
#     their own libffmpeg.so etc.) -> disabled, deps come from the table
#   * brp scripts stripping binaries / mangling shebangs -> disabled
#
# Usage: deb2rpm.sh            (no arguments: converts the newest .deb in the
#                               current directory, or else next to this script)
#        deb2rpm.sh [-o OUTDIR] [-r RELEASE] [-R "extra requires"]
#                   [-l /path/link=/target ...] [--no-scripts] [package.deb]
#   Known packages get their fixes automatically (see PACKAGE PROFILES below).
#   -o  output directory (default: the directory the .deb is in)
#   -r  rpm release number (default: from the profile, else 1)
#   -R  extra Fedora packages to Require (space separated)
#   -l  add a symlink to the package (repeatable), e.g. for a library the
#       bundled binaries expect under a Debian soname
set -euo pipefail

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'
    exit "${1:-0}"
}

OUTDIR=""
RELEASE=""
EXTRA_REQUIRES=""
LINKS=()
WITH_SCRIPTS=1
DEB=""

while [ $# -gt 0 ]; do
    case "$1" in
        -o) OUTDIR=$2; shift 2 ;;
        -r) RELEASE=$2; shift 2 ;;
        -R) EXTRA_REQUIRES=$2; shift 2 ;;
        -l) LINKS+=("$2"); shift 2 ;;
        --no-scripts) WITH_SCRIPTS=0; shift ;;
        -h|--help) usage 0 ;;
        -*) echo "unknown option: $1" >&2; usage 1 ;;
        *) DEB=$1; shift ;;
    esac
done

# No .deb given: take the newest one in the current dir, else the script's dir
if [ -z "$DEB" ]; then
    for dir in "$PWD" "$(dirname "$(realpath "$0")")"; do
        DEB=$(ls -t "$dir"/*.deb 2>/dev/null | head -n1 || true)
        [ -n "$DEB" ] && break
    done
    [ -n "$DEB" ] || { echo "error: no .deb found in $PWD or next to this script" >&2; usage 1; }
    echo ">> using $DEB"
fi
[ -f "$DEB" ] || { echo "error: '$DEB' not found" >&2; exit 1; }
DEB=$(realpath "$DEB")
[ -n "$OUTDIR" ] || OUTDIR=$(dirname "$DEB")
mkdir -p "$OUTDIR"
OUTDIR=$(realpath "$OUTDIR")

for t in alien rpmbuild dpkg-deb rpm; do
    command -v "$t" >/dev/null || { echo "error: '$t' is required" >&2; exit 1; }
done

# ---- Debian -> Fedora dependency names (extend as needed) -------------------
declare -A DEPMAP=(
    [libgtk-3-0]=gtk3            [libgtk-3-0t64]=gtk3
    [libgtk2.0-0]=gtk2           [libnotify4]=libnotify
    [libnss3]=nss                [libxss1]=libXScrnSaver
    [libxtst6]=libXtst           [xdg-utils]=xdg-utils
    [libatspi2.0-0]=at-spi2-core [libatspi2.0-0t64]=at-spi2-core
    [libuuid1]=libuuid           [libsecret-1-0]=libsecret
    [libappindicator3-1]=libappindicator-gtk3
    [libayatana-appindicator3-1]=libayatana-appindicator-gtk3
    [libasound2]=alsa-lib        [libasound2t64]=alsa-lib
    [libgbm1]=mesa-libgbm        [libdrm2]=libdrm
    [libx11-xcb1]=libX11-xcb     [libxcb-dri3-0]=libxcb
    [libxkbfile1]=libxkbfile     [libcups2]=cups-libs
    [libcups2t64]=cups-libs      [libdbus-1-3]=dbus-libs
    [libglib2.0-0]=glib2         [libglib2.0-0t64]=glib2
    [libnspr4]=nspr              [libpango-1.0-0]=pango
    [libcairo2]=cairo            [libexpat1]=expat
    [libxrandr2]=libXrandr       [libxcomposite1]=libXcomposite
    [libxdamage1]=libXdamage     [libxfixes3]=libXfixes
    [libxkbcommon0]=libxkbcommon [libgconf-2-4]=GConf2
    [libcurl4]=libcurl           [libssl3]=openssl-libs
    [zlib1g]=zlib                [libstdc++6]=libstdc++
    [libc6]=glibc                [libgcc-s1]=libgcc
    [python3]=python3            [bash]=bash
)

# "a (>= 1), b | c" -> one Fedora name per line (first known alternative wins)
translate_deps() {
    local field=$1 group alt name mapped found
    [ -n "$field" ] || return 0
    IFS=',' read -ra groups <<<"$field"
    for group in "${groups[@]}"; do
        found=""
        IFS='|' read -ra alts <<<"$group"
        for alt in "${alts[@]}"; do
            name=$(sed -E 's/\(.*\)//; s/:any//; s/[[:space:]]//g' <<<"$alt")
            [ -n "$name" ] || continue
            mapped=${DEPMAP[$name]:-}
            if [ -n "$mapped" ]; then echo "$mapped"; found=1; break; fi
        done
        [ -n "$found" ] || echo "warning: no Fedora mapping for dependency '$(sed 's/^ *//' <<<"$group")', skipped" >&2
    done
}

field() { dpkg-deb -f "$DEB" "$1" 2>/dev/null || true; }

PKG=$(field Package)
VER=$(field Version)
DEBARCH=$(field Architecture)
DESC1=$(field Description | head -n1 | sed 's/^[[:space:]]*//')
case "$DEBARCH" in
    amd64) ARCH=x86_64 ;;  arm64) ARCH=aarch64 ;;  armhf) ARCH=armv7hl ;;
    i386) ARCH=i686 ;;     all) ARCH=noarch ;;     *) ARCH=$DEBARCH ;;
esac

mapfile -t REQS < <(translate_deps "$(field Depends)"; translate_deps "$(field Pre-Depends)")
mapfile -t RECS < <(translate_deps "$(field Recommends)")

# ---- PACKAGE PROFILES: per-package fixes applied automatically --------------
PROFILE_RELEASE=""
case "$PKG" in
    simulator)  # Zepp OS simulator
        # The bundled qemu-system-arm (launched via start_qemu.sh) needs vte and
        # Ubuntu's libsasl2.so.2 soname; Fedora ships the same lib as .so.3.
        # start_qemu.sh puts qemu_linux/lib on LD_LIBRARY_PATH, so link it there.
        echo ">> applying profile: $PKG"
        EXTRA_REQUIRES+=" vte291 cyrus-sasl-lib"
        LINKS+=("/opt/simulator/resources/firmware/qemu_linux/lib/libsasl2.so.2=/usr/lib64/libsasl2.so.3")
        PROFILE_RELEASE=2
        ;;
esac
RELEASE=${RELEASE:-${PROFILE_RELEASE:-1}}

for r in $EXTRA_REQUIRES; do REQS+=("$r"); done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/deb2rpm.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

echo ">> alien: generating build tree for $PKG $VER ($DEBARCH -> $ARCH)"
alien --to-rpm --generate --keep-version "$DEB" 2>&1 | grep -v 'not running as root\|Ownerships of files' || true
TREE=$(find "$WORK" -mindepth 1 -maxdepth 1 -type d | head -n1)
SPEC=$(find "$TREE" -maxdepth 1 -name '*.spec' | head -n1)
[ -n "$SPEC" ] || { echo "error: alien did not produce a spec" >&2; exit 1; }

# ---- Extra symlinks -------------------------------------------------------
LINKFILES=()
for l in "${LINKS[@]}"; do
    lp=${l%%=*}; lt=${l#*=}
    [[ "$lp" == /* && -n "$lt" && "$l" == *=* ]] || { echo "error: bad -l '$l' (want /abs/link=target)" >&2; exit 1; }
    mkdir -p "$TREE$(dirname "$lp")"
    ln -sfn "$lt" "$TREE$lp"
    LINKFILES+=("\"$lp\"")
    echo ">> adding symlink $lp -> $lt"
done

# ---- Build the new spec header -------------------------------------------
HDR="$WORK/header"
{
    echo "Buildroot: $TREE"
    echo "Name: $PKG"
    echo "Version: $(sed 's/-/_/g; s/^[0-9]*://' <<<"$VER")"
    echo "Release: $RELEASE"
    echo "Summary: ${DESC1:-$PKG (converted from .deb)}"
    echo "License: $(field License | grep -v '^unknown$' || true)" | sed 's/: $/: Proprietary/'
    echo "BuildArch: $ARCH"
    echo "AutoReqProv: no"
    for r in $(printf '%s\n' "${REQS[@]}" | awk 'NF && !seen[$0]++'); do echo "Requires: $r"; done
    for r in $(printf '%s\n' "${RECS[@]}" | awk 'NF && !seen[$0]++'); do echo "Recommends: $r"; done
    url=$(field Homepage)
    [[ "$url" =~ ^https?://[a-zA-Z0-9-]+\.[a-zA-Z] ]] && echo "URL: $url"
    cat <<'EOF'

%define _rpmdir ../
%define _rpmfilename %%{NAME}-%%{VERSION}-%%{RELEASE}.%%{ARCH}.rpm
%define _unpackaged_files_terminate_build 0
%define _build_id_links none
%define _buildhost localhost
%define debug_package %{nil}
%global __os_install_post %{nil}
%global __brp_mangle_shebangs %{nil}

EOF
} >"$HDR"

# ---- Maintainer scripts: embed original scripts verbatim -----------------
# rpm passes a count ($1) instead of Debian's action names; scripts that
# branch on "configure"/"remove"/"upgrade" may need manual review.
SCRIPTS="$WORK/scripts"
: >"$SCRIPTS"
if [ "$WITH_SCRIPTS" = 1 ]; then
    dpkg-deb -e "$DEB" "$WORK/control"
    for pair in preinst:pre postinst:post prerm:preun postrm:postun; do
        deb=${pair%%:*}; rpmsec=${pair##*:}
        f="$WORK/control/$deb"
        [ -s "$f" ] || continue
        interp=/bin/sh
        head -n1 "$f" | grep -q bash && interp=/bin/bash
        echo ">> embedding $deb as %$rpmsec (-p $interp)"
        { echo "%$rpmsec -p $interp"; sed '1{/^#!/d}' "$f"; echo; } >>"$SCRIPTS"
    done
fi

# ---- %description and %files from alien's spec, with system dirs removed --
is_system_dir() {
    local d=${1%/}
    [ -z "$d" ] && return 0
    case "$d" in
        /opt|/usr|/usr/bin|/usr/sbin|/usr/lib|/usr/lib64|/usr/libexec|/usr/share|\
        /usr/share/doc|/usr/share/applications|/usr/share/icons|/usr/share/pixmaps|\
        /usr/share/man|/usr/share/man/*|/usr/share/mime|/usr/share/mime/*|\
        /usr/share/metainfo|/usr/share/licenses|/usr/local|/usr/local/*|\
        /etc|/var|/var/lib|/var/log|/bin|/sbin|/lib|/lib64) return 0 ;;
    esac
    # anything already owned by an installed package (e.g. hicolor icon dirs)
    [ -d "$d" ] && rpm -qf --quiet "$d" 2>/dev/null && return 0
    return 1
}

BODY="$WORK/body"
awk '/^%description/{p=1} p' "$SPEC" >"$WORK/alien_body"
{
    while IFS= read -r line; do
        if [[ "$line" == "%files" ]]; then
            echo "%files"
            echo "%defattr(-,root,root,-)"
            for lf in "${LINKFILES[@]}"; do echo "$lf"; done
        elif [[ "$line" =~ ^%dir\ \"(.*)\"$ ]] && is_system_dir "${BASH_REMATCH[1]}"; then
            continue
        else
            printf '%s\n' "$line"
        fi
    done <"$WORK/alien_body"
} >"$BODY"

cat "$HDR" "$SCRIPTS" "$BODY" >"$SPEC"

echo ">> rpmbuild"
( cd "$TREE" && rpmbuild --buildroot="$TREE" -bb --target "$ARCH" "$SPEC" ) >"$WORK/rpmbuild.log" 2>&1 || {
    cat "$WORK/rpmbuild.log" >&2; echo "error: rpmbuild failed" >&2; exit 1; }

RPM=$(find "$WORK" -maxdepth 1 -name '*.rpm' | head -n1)
[ -n "$RPM" ] || { cat "$WORK/rpmbuild.log" >&2; echo "error: no rpm produced" >&2; exit 1; }
mv -f "$RPM" "$OUTDIR/"
echo ">> done: $OUTDIR/$(basename "$RPM")"
