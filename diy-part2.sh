#!/usr/bin/env bash
#
# diy-part2.sh  ---  runs AFTER `./scripts/feeds install -a`
#
#  1. default LAN IP 192.168.2.1 + hostname Phicomm-K3
#  2. drop the duplicate k3screenctrl implementation from DEVICE_PACKAGES
#  3. apply the verified K3 screen patches (UAF, DSA ports, firewall4)
#  4. optional kernel uart1 fix (only if /dev/ttyS1 is really missing)
#  5. ship sane default uci values (flow offload + zh-cn UI + screen settings)
#
# Environment (optional):
#   SOURCE_REF   LEDE ref (default: master) - logging only
#   UART1_FIX    "0" (default) | "1" -> add the 906-BCM5301x-uart1 kernel patch
#
# The patch files live next to this script in patches/ and were verified to
# apply cleanly (and to produce a compiling script) against
# lwz322/k3screenctrl@d8896cfad4bdf39f58999f9420807f986300bada.
#
set -euo pipefail

SOURCE_REF="${SOURCE_REF:-master}"
UART1_FIX="${UART1_FIX:-0}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_SRC="$SCRIPT_DIR/patches"

log()  { printf '>>> diy-part2: %s\n' "$*"; }
warn() { printf '!!! diy-part2 WARN: %s\n' "$*"; }
die()  { printf '!!! diy-part2: %s\n' "$*" >&2; exit 1; }
need() { grep -qF -- "$2" "$1" || die "expected '$2' in $1 (upstream layout changed?)"; }

[ -d target/linux ] || die "not a lede tree (target/linux is missing)"
log "SOURCE_REF=$SOURCE_REF  UART1_FIX=$UART1_FIX  PATCH_SRC=$PATCH_SRC"

# ===========================================================================
# 1. default LAN IP + hostname
# ===========================================================================
CG="package/base-files/files/bin/config_generate"
[ -f "$CG" ] || die "$CG missing"

grep -q '192\.168\.2\.1' "$CG" || sed -i 's/192\.168\.1\.1/192.168.2.1/g' "$CG"
need "$CG" '192.168.2.1'
log "default LAN IP -> 192.168.2.1"

grep -q "hostname='Phicomm-K3'" "$CG" || sed -i "s/hostname='LEDE'/hostname='Phicomm-K3'/" "$CG"
need "$CG" "hostname='Phicomm-K3'"
log "default hostname -> Phicomm-K3"

# ===========================================================================
# 2. remove the duplicate screen implementation from the K3 profile
#
# master lists:
#   DEVICE_PACKAGES := $(IEEE8021X) kmod-brcmfmac k3wifi $(USB3_PACKAGES) k3screenctrl
#
# `k3screenctrl` here is package/lean/k3screenctrl (updateing fork), while
# luci-app-k3screenctrl depends on the packages-feed `phicomm-k3screenctrl`
# (lwz322 fork). Both install /usr/bin/k3screenctrl AND
# /etc/init.d/k3screenctrl, so selecting both causes a file conflict plus a
# broken init script. Keep lwz322 (7 screens + OUI + weather), drop lean's.
# ===========================================================================
IMG="target/linux/bcm53xx/image/Makefile"
[ -f "$IMG" ] || die "$IMG missing"

BLOCK=$(sed -n '/define Device\/phicomm_k3/,/^endef/p' "$IMG")
[ -n "$BLOCK" ] || die "Device/phicomm_k3 not found in $IMG"

if printf '%s\n' "$BLOCK" | grep -q 'k3screenctrl'; then
  sed -i -E '/define Device\/phicomm_k3/,/^endef/ s/[[:space:]]+k3screenctrl[[:space:]]*$//' "$IMG"
  BLOCK=$(sed -n '/define Device\/phicomm_k3/,/^endef/p' "$IMG")
  printf '%s\n' "$BLOCK" | grep -q 'k3screenctrl' && die "failed to drop k3screenctrl from DEVICE_PACKAGES"
  printf '%s\n' "$BLOCK" | grep -q 'k3wifi'        || die "k3wifi lost from DEVICE_PACKAGES"
  printf '%s\n' "$BLOCK" | grep -q 'kmod-brcmfmac' || die "kmod-brcmfmac lost from DEVICE_PACKAGES"
  log "dropped duplicate k3screenctrl; phicomm_k3 now:"
  printf '%s\n' "$BLOCK" | grep 'DEVICE_PACKAGES' | sed 's/^/    /'
else
  log "phicomm_k3 does not list k3screenctrl (already clean upstream)"
fi

# ===========================================================================
# 3. the screen packages must come from the feeds
# ===========================================================================
SC_DIR="feeds/packages/utils/phicomm-k3screenctrl"
SC_LUCI_DIR="feeds/luci/applications/luci-app-k3screenctrl"

[ -d "$SC_DIR" ] || die "$SC_DIR missing: the packages feed does not ship the K3 screen driver.
    Check that feeds.conf.default still points at coolsnowwolf/packages, or build with source_ref=20251001."
[ -d "$SC_LUCI_DIR" ] || die "$SC_LUCI_DIR missing: the luci feed does not ship luci-app-k3screenctrl.
    Check the luci feed branch, or build with source_ref=20251001."
log "screen driver : $SC_DIR"
log "screen luci   : $SC_LUCI_DIR"

# ===========================================================================
# 4. verified screen patches
#
#  000-infocenter-uaf.patch
#     src/infocenter.c dereferences `stopped_at` (which points into the
#     buffer freed one line above) before returning: a use-after-free and the
#     cause of the "Segmentation fault" seen when running k3screenctrl by hand.
#  020-port-sh-dsa.patch
#     port.sh reads link state through `swconfig`, which disappeared with the
#     bcm53xx DSA migration (21.02+). Rewritten with `ip link`, mapping the
#     silkscreen LAN1/LAN2/LAN3/WAN labels onto lan2/lan1/lan3/wan.
#  030-host-sh-fw4.patch
#     host.sh builds iptables chains for per-host accounting. firewall4
#     images may not ship iptables at all; degrade to 0-speed entries
#     instead of erroring on every refresh.
# ===========================================================================
PDIR="$SC_DIR/patches"
mkdir -p "$PDIR"

for p in 000-infocenter-uaf.patch 020-port-sh-dsa.patch 030-host-sh-fw4.patch; do
  [ -f "$PATCH_SRC/$p" ] || die "missing $PATCH_SRC/$p"
  cp -f "$PATCH_SRC/$p" "$PDIR/$p"
done

# The package build applies patches from ./patches with -p1 (patch-kernel.sh).
# Fail loudly here rather than half-way through a 90 minute kernel build.
# PDIR is relative to the lede tree, so make it absolute before we cd elsewhere
# for the dry-run (a relative redirection inside `cd "$TMPD"` fails with
# "No such file or directory" and would wrongly disable every patch).
PDIR_ABS="$(cd "$PDIR" && pwd)"
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT
for p in 000-infocenter-uaf.patch 020-port-sh-dsa.patch 030-host-sh-fw4.patch; do
  case "$p" in
    000-*) UPD_URL="https://github.com/lwz322/k3screenctrl/raw/d8896cfad4bdf39f58999f9420807f986300bada/src/infocenter.c"; tgt="src/infocenter.c" ;;
    020-*) UPD_URL="https://github.com/lwz322/k3screenctrl/raw/d8896cfad4bdf39f58999f9420807f986300bada/lib/k3screenctrl/port.sh"; tgt="lib/k3screenctrl/port.sh" ;;
    030-*) UPD_URL="https://github.com/lwz322/k3screenctrl/raw/d8896cfad4bdf39f58999f9420807f986300bada/lib/k3screenctrl/host.sh"; tgt="lib/k3screenctrl/host.sh" ;;
  esac
  T="$TMPD/${p%.patch}"
  mkdir -p "$T/$(dirname "$tgt")"
  if wget -q -T 20 -O "$T/$tgt" "$UPD_URL"; then
    if ( cd "$T" && patch -p1 --dry-run --silent < "$PDIR_ABS/$p" >/dev/null 2>&1 ); then
      log "patch pre-flight OK: $p ($tgt)"
    else
      warn "patch pre-flight FAILED for $p - upstream changed, disabling it"
      rm -f "$PDIR/$p"
    fi
  else
    warn "could not fetch $UPD_URL - skipping pre-flight for $p"
  fi
done

log "screen patches installed into $PDIR:"
ls -1 "$PDIR" | sed 's/^/    /'

# The LuCI app must resolve its runtime dependency to whatever package name
# the driver ends up using.
need "$SC_LUCI_DIR/Makefile" "+phicomm-k3screenctrl"
log "luci-app-k3screenctrl depends on +phicomm-k3screenctrl (matches the feed package)"

# ===========================================================================
# 5. optional kernel uart1 fix
#
# The K3 LCD talks over /dev/ttyS1 (uart1). Lean carried this patch on 5.4
# because ns-pinmux failed to probe and the port never registered. On 6.x the
# pin controller sits at 0x1800c1c0 and uart1 is described correctly, so this
# stays OFF unless /dev/ttyS1 is really missing after boot.
# ===========================================================================
if [ "$UART1_FIX" = "1" ]; then
  KP="target/linux/bcm53xx/patches-6.18"
  if [ -d "$KP" ]; then
    cp -f "$PATCH_SRC/906-BCM5301x-uart1.patch" "$KP/906-BCM5301x-uart1.patch" 2>/dev/null \
      || warn "patches/906-BCM5301x-uart1.patch not shipped - uart1 fix skipped"
    [ -f "$KP/906-BCM5301x-uart1.patch" ] && log "uart1 kernel patch -> $KP/906-BCM5301x-uart1.patch"
  else
    warn "$KP not found - uart1 patch skipped"
  fi
else
  log "uart1 kernel patch not requested (UART1_FIX=0)"
fi

# ===========================================================================
# 5b. company captive-portal state tracker (k3portal)
#
# The K3 only does plain NAT forwarding: the company gateway answers
# unauthenticated HTTP requests with a 302 to its portal, so the real portal
# page is rendered by the downstream device's own browser.  These files only
# observe the WAN IPv4 address and report whether it is inside the company
# authenticated subnet.  They never touch netfilter, DNS or routing.
#
# Files live in files/ next to this script and are installed into
# package/base-files/files/ (base-files is always part of the image).
# ===========================================================================
PORTAL_SRC="$SCRIPT_DIR/files"
if [ -d "$PORTAL_SRC" ]; then
  cp -a "$PORTAL_SRC/." "package/base-files/files/"
  # The patched dropbear binary must NOT be owned by base-files: apk/opkg
  # refuses to install the dropbear package when base-files already owns
  # usr/sbin/dropbear ("trying to overwrite ... owned by base-files").
  # Ship it as an image overlay file ($TOPDIR/files) instead; prepare_rootfs
  # copies that onto the rootfs after the packages are installed.
  if [ -f "$PORTAL_SRC/usr/sbin/dropbear" ]; then
    rm -f package/base-files/files/usr/sbin/dropbear
    rmdir package/base-files/files/usr/sbin 2>/dev/null || true
    mkdir -p files/usr/sbin
    install -m 0755 "$PORTAL_SRC/usr/sbin/dropbear" files/usr/sbin/dropbear
    log "patched dropbear -> files/usr/sbin/dropbear (rootfs overlay, not base-files)"
  fi
  for f in \
    package/base-files/files/etc/init.d/k3portalwatch \
    package/base-files/files/usr/libexec/k3portal-lib.sh \
    package/base-files/files/usr/libexec/k3portal-watch \
    package/base-files/files/usr/bin/k3portal \
    package/base-files/files/etc/uci-defaults/99-phicomm-k3-portal; do
    [ -f "$f" ] || die "portal file missing after copy: $f"
  done
  chmod +x \
    package/base-files/files/etc/init.d/k3portalwatch \
    package/base-files/files/usr/libexec/k3portal-lib.sh \
    package/base-files/files/usr/libexec/k3portal-watch \
    package/base-files/files/usr/bin/k3portal \
    package/base-files/files/etc/uci-defaults/99-phicomm-k3-portal
  log "portal files installed from $PORTAL_SRC"
else
  warn "$PORTAL_SRC not found - k3portal not installed"
fi

# ===========================================================================
# 6. default runtime configuration
#
# base-files is always installed, so its uci-defaults are a reliable place
# for defaults (default-settings comes from the lean feed and may be absent).
# ===========================================================================
UD="package/base-files/files/etc/uci-defaults"
mkdir -p "$UD"
cat > "$UD/99-phicomm-k3" <<'EOF'
#!/bin/sh
#
# Phicomm K3 defaults:
#  - nft flow offloading (firewall4 images have no luci-app-turboacc; its
#    FastPath engine is firewall3-only)
#  - Chinese UI
#  - screen settings that need no API key
#
uci -q batch <<-EOT
	set firewall.@defaults[0].flow_offloading='1'
	set firewall.@defaults[0].flow_offloading_hw='0'
EOT
uci -q commit firewall

[ -f /etc/config/luci ] && {
	uci -q set luci.main.lang='zh-cn'
	uci -q commit luci
}

[ -f /etc/config/k3screenctrl ] && {
	uci -q batch <<-EOT
		set k3screenctrl.@general[0].screen_time='30'
		set k3screenctrl.@general[0].refresh_time='2'
		set k3screenctrl.@general[0].showmore='1'
		set k3screenctrl.@general[0].psk_hide='1'
		set k3screenctrl.@general[0].update_time='0'
	EOT
	uci -q commit k3screenctrl
	/etc/init.d/k3screenctrl enable
}

exit 0
EOF
chmod +x "$UD/99-phicomm-k3"
log "uci-defaults -> $UD/99-phicomm-k3"

# ===========================================================================
# 7. summary
# ===========================================================================
echo "=========== diy-part2 summary ==========="
echo "LAN IP      : $(grep -o '192\.168\.2\.1' "$CG" | head -n1)"
echo "hostname    : $(grep -o "hostname='Phicomm-K3'" "$CG" | head -n1)"
echo "screen drv  : $SC_DIR"
echo "screen luci : $SC_LUCI_DIR"
echo "patches     : $(ls -1 "$PDIR" 2>/dev/null | tr '\n' ' ')"
echo "uart1 fix   : $UART1_FIX"
echo "portal      : k3portal (files/ -> package/base-files/files)"
echo "dropbear    : patched binary (files/usr/sbin/dropbear)"
echo "========================================="
log "done"
