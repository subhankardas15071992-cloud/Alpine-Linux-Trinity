#!/bin/sh
# build-tde-alpine-v4.sh
# Compiles Trinity Desktop Environment (TDE R14.1.5) from source on Alpine Linux (x86_64)
# Includes VirtualBox guest integration, Q4OS Bourbon launcher patch fetching/config,
# TDM (Trinity Display Manager) OpenRC service, and optional extra TDE application suites.

set -eu

TDE_VERSION="${TDE_VERSION:-r14.1.5}"
TDE_PREFIX="${TDE_PREFIX:-/opt/trinity}"
TDE_SYSCONFDIR="${TDE_SYSCONFDIR:-/etc/trinity}"
BUILD_ROOT="${BUILD_ROOT:-/usr/src/tde}"
JOBS="${JOBS:-$(nproc)}"
TDE_GIT_BASE="https://mirror.git.trinitydesktop.org/gitea/TDE"
Q4OS_TDEBASE_PATCH_URL="${Q4OS_TDEBASE_PATCH_URL:-}"
BUILD_EXTRAS="${BUILD_EXTRAS:-1}"

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run this script as root (e.g., via doas or su)."
    exit 1
fi

echo "==> [1/8] Enabling Alpine community repository & updating packages..."
if ! grep -Eq '^[^#].*/community' /etc/apk/repositories; then
    ALPINE_VER=$(cut -d. -f1,2 /etc/alpine-release)
    echo "https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/community" >> /etc/apk/repositories
fi
apk update

echo "==> [2/8] Installing toolchain, Xorg, VirtualBox additions, and TDE build dependencies..."
apk add --no-cache \
    build-base cmake ninja pkgconf git curl wget patch tar xz gzip bzip2 \
    perl python3 bison flex gperf coreutils findutils diffutils \
    xorg-server xinit xf86-video-vmware xf86-video-vesa xf86-input-libinput \
    mesa-dri-gallium virtualbox-guest-additions virtualbox-guest-additions-x11 \
    dbus dbus-x11 elogind polkit-elogind udev \
    libx11-dev libxext-dev libxft-dev libxrender-dev libxrandr-dev libxcursor-dev \
    libxinerama-dev libxcomposite-dev libxdamage-dev libxfixes-dev libxmu-dev \
    libxtst-dev libxkbfile-dev libxxf86vm-dev xcb-util-dev \
    freetype-dev fontconfig-dev ttf-dejavu \
    libpng-dev libjpeg-turbo-dev tiff-dev giflib-dev libmng-dev \
    zlib-dev openssl-dev pcre2-dev icu-dev libxml2-dev libxslt-dev \
    alsa-lib-dev audiofile-dev libvorbis-dev libogg-dev libmad-dev \
    glib-dev dbus-glib-dev avahi-dev cups-dev \
    libusb-dev eudev-dev linux-pam-dev shadow \
    poppler-dev lcms2-dev sane-dev libexif-dev libgphoto2-dev \
    libarchive-dev gmp-dev net-snmp-dev lm-sensors-dev

echo "==> [3/8] Enabling core system services (dbus, elogind, udev, virtualbox)..."
rc-update add dbus default || true
rc-update add elogind default || true
rc-update add udev sysinit || true
rc-update add virtualbox-guest-additions default || true
service dbus start || true
service elogind start || true

echo "==> [4/8] Configuring TDE environment paths..."
cat <<EOF > /etc/profile.d/trinity.sh
export TDEDIR=${TDE_PREFIX}
export PATH=${TDE_PREFIX}/bin:\$PATH
export LD_LIBRARY_PATH=${TDE_PREFIX}/lib:${TDE_PREFIX}/lib64:\${LD_LIBRARY_PATH:-}
export PKG_CONFIG_PATH=${TDE_PREFIX}/lib/pkgconfig:${TDE_PREFIX}/share/pkgconfig:\${PKG_CONFIG_PATH:-}
export XDG_DATA_DIRS=${TDE_PREFIX}/share:/usr/local/share:/usr/share:\${XDG_DATA_DIRS:-}
export XDG_CONFIG_DIRS=${TDE_SYSCONFDIR}:/etc/xdg:\${XDG_CONFIG_DIRS:-}
export MANPATH=${TDE_PREFIX}/man:\${MANPATH:-}
EOF

# Register library paths in musl dynamic linker
MUSL_ARCH=$(uname -m)
LD_PATH_FILE="/etc/ld-musl-${MUSL_ARCH}.path"
if [ ! -f "$LD_PATH_FILE" ]; then
    printf "/lib\n/usr/local/lib\n/usr/lib\n" > "$LD_PATH_FILE"
fi
grep -qxF "${TDE_PREFIX}/lib" "$LD_PATH_FILE" || echo "${TDE_PREFIX}/lib" >> "$LD_PATH_FILE"

# shellcheck disable=SC1091
. /etc/profile.d/trinity.sh

mkdir -p "$BUILD_ROOT"
cd "$BUILD_ROOT"

clone_module() {
    mod="$1"
    if [ ! -d "$BUILD_ROOT/$mod" ]; then
        echo "--- Cloning $mod ($TDE_VERSION) ---"
        git clone --depth 1 --branch "$TDE_VERSION" "${TDE_GIT_BASE}/${mod}.git" "$BUILD_ROOT/$mod"
    else
        echo "--- Using existing source for $mod ---"
    fi
}

build_cmake_module() {
    mod="$1"
    shift
    clone_module "$mod"
    mkdir -p "$BUILD_ROOT/${mod}/build"
    cd "$BUILD_ROOT/${mod}/build"
    cmake .. \
        -DCMAKE_INSTALL_PREFIX="${TDE_PREFIX}" \
        -DSYSCONF_INSTALL_DIR="${TDE_SYSCONFDIR}" \
        -DCMAKE_BUILD_TYPE=RelWithDebInfo \
        -DWITH_ALL_OPTIONS=ON \
        "$@"
    make -j"$JOBS"
    make install
    cd "$BUILD_ROOT"
}

apply_q4os_bourbon_patch() {
    tdebase_dir="$BUILD_ROOT/tdebase"
    patch_workdir="$BUILD_ROOT/q4os-bourbon-patch"
    mkdir -p "$patch_workdir"
    cd "$patch_workdir"

    echo "--- Searching for Q4OS tdebase Bourbon launcher source diff ---"
    src_archive=""

    if [ -n "$Q4OS_TDEBASE_PATCH_URL" ]; then
        echo "Using user-supplied Q4OS_TDEBASE_PATCH_URL: $Q4OS_TDEBASE_PATCH_URL"
        if [ -f "$Q4OS_TDEBASE_PATCH_URL" ]; then
            cp "$Q4OS_TDEBASE_PATCH_URL" "$patch_workdir/"
            src_archive="$patch_workdir/$(basename "$Q4OS_TDEBASE_PATCH_URL")"
        else
            fname=$(basename "$Q4OS_TDEBASE_PATCH_URL")
            if curl -fsSL "$Q4OS_TDEBASE_PATCH_URL" -o "$patch_workdir/$fname"; then
                src_archive="$patch_workdir/$fname"
            fi
        fi
    else
        for suite in trixie bookworm bullseye; do
            repo_base="https://q4os.org/qtderepo"
            sources_url="${repo_base}/dists/${suite}/main/source/Sources.gz"
            if curl -fsSL "$sources_url" -o "$patch_workdir/Sources.gz" 2>/dev/null; then
                gunzip -f "$patch_workdir/Sources.gz"
                if grep -q "^Package: tdebase-trinity" "$patch_workdir/Sources"; then
                    pkg_dir=$(awk '/^Package: tdebase-trinity/,/^$/ { if ($1 == "Directory:") print $2 }' "$patch_workdir/Sources" | head -n1)
                    diff_file=$(awk '/^Package: tdebase-trinity/,/^$/ { if ($3 ~ /\.(debian\.tar\.(xz|gz|bz2)|diff\.gz)$/) print $3 }' "$patch_workdir/Sources" | head -n1)
                    if [ -n "$pkg_dir" ] && [ -n "$diff_file" ]; then
                        full_url="${repo_base}/${pkg_dir}/${diff_file}"
                        echo "Found Q4OS tdebase source diff: $full_url"
                        if curl -fsSL "$full_url" -o "$patch_workdir/$diff_file"; then
                            src_archive="$patch_workdir/$diff_file"
                            break
                        fi
                    fi
                fi
            fi
        done
    fi

    if [ -z "$src_archive" ] || [ ! -f "$src_archive" ]; then
        echo "WARNING: Remote Q4OS APT Sources index did not expose a tdebase-trinity diff archive."
        echo "         Proceeding with upstream tdebase + BourbonMenu kickerrc layout settings."
        echo "         Tip: If you obtain Q4OS's tdebase .debian.tar.xz or .patch file, re-run with:"
        echo "              Q4OS_TDEBASE_PATCH_URL=/path/to/file ./build-tde-alpine-v4.sh"
        cd "$BUILD_ROOT"
        return 0
    fi

    echo "--- Extracting and applying Q4OS patches to tdebase ---"
    case "$src_archive" in
        *.tar.xz) tar -xJf "$src_archive" -C "$patch_workdir" ;;
        *.tar.gz|*.tgz) tar -xzf "$src_archive" -C "$patch_workdir" ;;
        *.tar.bz2) tar -xjf "$src_archive" -C "$patch_workdir" ;;
        *.diff.gz)
            gunzip -c "$src_archive" > "$patch_workdir/q4os-tdebase.diff"
            patch -d "$tdebase_dir" -p1 < "$patch_workdir/q4os-tdebase.diff"
            cd "$BUILD_ROOT"
            return 0
            ;;
        *.patch|*.diff)
            patch -d "$tdebase_dir" -p1 < "$src_archive"
            cd "$BUILD_ROOT"
            return 0
            ;;
    esac

    if [ -f "$patch_workdir/debian/patches/series" ]; then
        while IFS= read -r p || [ -n "$p" ]; do
            case "$p" in
                ""|\#*) continue ;;
            esac
            p_clean=$(echo "$p" | awk '{print $1}')
            p_path="$patch_workdir/debian/patches/$p_clean"
            if [ -f "$p_path" ]; then
                echo "Applying patch: $p_clean"
                if ! patch -d "$tdebase_dir" -p1 --batch --forward < "$p_path"; then
                    echo "WARNING: Patch $p_clean did not apply cleanly; continuing..."
                fi
            fi
        done < "$patch_workdir/debian/patches/series"
    else
        find "$patch_workdir" -type f \( -name "*.patch" -o -name "*.diff" \) | sort | while IFS= read -r p_path; do
            echo "Applying patch: $(basename "$p_path")"
            patch -d "$tdebase_dir" -p1 --batch --forward < "$p_path" || true
        done
    fi

    cd "$BUILD_ROOT"
}

echo "==> [5/8] Building TDE Core Libraries & Desktop (this will take a while)..."

# 1. tqt3 (must be built with standard configure/make)
clone_module "tqt3"
cd "$BUILD_ROOT/tqt3"
if [ ! -f Makefile ]; then
    echo yes | ./configure \
        -prefix "${TDE_PREFIX}" \
        -sysconfdir "${TDE_SYSCONFDIR}" \
        -thread -shared -fast -no-exceptions \
        -platform linux-g++ \
        -system-zlib -system-libpng -system-libjpeg -system-libmng \
        -sm -xft -xrender -xrandr -xcursor -xinerama -xshape \
        -inputmethod -glibmainloop
fi
make -j"$JOBS"
make install
cd "$BUILD_ROOT"

# 2. Core TDE CMake dependencies
build_cmake_module "tqtinterface"
build_cmake_module "arts"
build_cmake_module "dbus-tqt"
build_cmake_module "dbus-1-tqt"
build_cmake_module "tqca-tls"
build_cmake_module "libart-lgpl"
build_cmake_module "avahi-tqt"

# 3. Core TDE libraries
build_cmake_module "tdelibs" -DWITH_LIBART=ON -DWITH_UPOWER=OFF

# 4. Clone tdebase, apply Q4OS Bourbon patch if available, and compile with TDM enabled
clone_module "tdebase"
apply_q4os_bourbon_patch
build_cmake_module "tdebase" \
    -DBUILD_TDM=ON \
    -DWITH_PAM=ON \
    -DWITH_SHADOW=ON \
    -DWITH_XCOMPOSITE=ON \
    -DWITH_XRANDR=ON \
    -DWITH_XINERAMA=ON

echo "==> [6/8] Building extra TDE application suites (BUILD_EXTRAS=${BUILD_EXTRAS})..."
if [ "$BUILD_EXTRAS" = "1" ]; then
    EXTRA_MODULES="tdeutils tdegraphics tdeartwork tdemultimedia tdenetwork tdepim tdeadmin"
    for extra_mod in $EXTRA_MODULES; do
        echo "=== Building extra module: $extra_mod ==="
        if ! build_cmake_module "$extra_mod"; then
            echo "WARNING: Optional module $extra_mod failed to build; continuing with remaining modules..."
        fi
    done
else
    echo "Skipping extra TDE modules (set BUILD_EXTRAS=1 to enable)."
fi

echo "==> [7/8] Configuring Q4OS Bourbon Launcher defaults & VirtualBox autostart..."
mkdir -p "${HOME}/.trinity/share/config"
cat <<EOF > "${HOME}/.trinity/share/config/kickerrc"
[General]
BourbonMenu=true
BourbonSysViewBackgroundColor=240,244,249
ShowToolTips=true
MenuEntryHeight=26
UseSidePixmap=false
EOF

cat <<EOF > "${HOME}/.xinitrc"
#!/bin/sh
. /etc/profile.d/trinity.sh
VBoxClient-all >/dev/null 2>&1 || true
exec ${TDE_PREFIX}/bin/starttde
EOF
chmod +x "${HOME}/.xinitrc"

# Autostart VirtualBox Guest Additions client inside TDM sessions
mkdir -p "${TDE_PREFIX}/share/autostart"
cat <<EOF > "${TDE_PREFIX}/share/autostart/vboxclient.desktop"
[Desktop Entry]
Type=Application
Name=VirtualBox Guest Additions Client
Exec=/usr/bin/VBoxClient-all
OnlyShowIn=TDE;
X-TDE-autostart-phase=1
EOF

echo "==> [8/8] Configuring TDM (Trinity Display Manager) as an OpenRC service..."
mkdir -p "${TDE_SYSCONFDIR}/tdm"
if [ -x "${TDE_PREFIX}/bin/gentdmconf" ]; then
    "${TDE_PREFIX}/bin/gentdmconf" --in "${TDE_SYSCONFDIR}/tdm" || true
fi

# Register Trinity Xsession for TDM
mkdir -p /usr/share/xsessions
cat <<EOF > /usr/share/xsessions/trinity.desktop
[Desktop Entry]
Encoding=UTF-8
Name=Trinity Desktop Environment
Comment=Trinity Desktop Environment (TDE)
Exec=${TDE_PREFIX}/bin/starttde
TryExec=${TDE_PREFIX}/bin/starttde
Type=Application
EOF

# Create OpenRC init script for TDM
cat <<EOF > /etc/init.d/tdm
#!/sbin/openrc-run

name="Trinity Display Manager"
description="Trinity Desktop Environment Display Manager (TDM)"
command="${TDE_PREFIX}/bin/tdm"
command_args="-nodaemon"
command_background=true
pidfile="/run/tdm.pid"

depend() {
    need dbus localmount
    use elogind udev logger
    after bootmisc consolefont modules
}

start_pre() {
    export TDEDIR="${TDE_PREFIX}"
    export PATH="${TDE_PREFIX}/bin:\$PATH"
    export LD_LIBRARY_PATH="${TDE_PREFIX}/lib:${TDE_PREFIX}/lib64:\${LD_LIBRARY_PATH:-}"
    export XDG_DATA_DIRS="${TDE_PREFIX}/share:/usr/local/share:/usr/share"
    export XDG_CONFIG_DIRS="${TDE_SYSCONFDIR}:/etc/xdg"
}
EOF
chmod +x /etc/init.d/tdm

rc-update add tdm default

echo "=================================================================="
echo " Trinity Desktop (${TDE_VERSION}) + Extras + TDM build complete!"
echo " Note: TDM blocks direct root graphical login by default."
echo " Create a standard user account before rebooting if needed:"
echo "   adduser <username>"
echo "   cp -r /root/.trinity /home/<username>/ && chown -R <username>:<username> /home/<username>/.trinity"
echo " Reboot now to boot straight into TDM, or run: service tdm start"
echo "=================================================================="
