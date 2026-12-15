#!/usr/bin/env bash
# Local smoke test: build a mock lede tree and run diy-part1.sh / diy-part2.sh.
set -uo pipefail

REPO="/c/Users/yqlxp/Documents/Project/斐讯K3"
W="$HOME/k3smoke"
rm -rf "$W"; mkdir -p "$W"

mk_tree() {
  local T="$W/lede"
  rm -rf "$T"
  mkdir -p "$T/target/linux/bcm53xx/image" \
           "$T/package/base-files/files/bin" \
           "$T/feeds/packages/utils/phicomm-k3screenctrl/patches" \
           "$T/feeds/luci/applications/luci-app-k3screenctrl" \
           "$T/package/lean/k3screenctrl"
  # feeds.conf.default as shipped by LEDE master
  cat > "$T/feeds.conf.default" <<'EOF'
src-git packages https://github.com/coolsnowwolf/packages.git
#src-git luci https://github.com/coolsnowwolf/luci.git
#src-git luci https://github.com/coolsnowwolf/luci.git;openwrt-23.05
src-git luci https://github.com/coolsnowwolf/luci.git;openwrt-25.12
src-git routing https://github.com/coolsnowwolf/routing.git
src-git telephony https://github.com/coolsnowwolf/telephony.git
src-git helloworld https://github.com/fw876/helloworld.git
EOF
  # K3 device definition
  cat > "$T/target/linux/bcm53xx/image/Makefile" <<'EOF'
define Device/phicomm_k3
  DEVICE_VENDOR := PHICOMM
  DEVICE_MODEL := K3
  DEVICE_PACKAGES := $(IEEE8021X) kmod-brcmfmac k3wifi $(USB3_PACKAGES) k3screenctrl
  IMAGES := trx
endef
TARGET_DEVICES += phicomm_k3
EOF
  # config_generate snippet
  cat > "$T/package/base-files/files/bin/config_generate" <<'EOF'
			case "$1" in
				lan) ipad=${ipaddr:-"192.168.1.1"} ;;
				*) ipad=${ipaddr:-"192.168.$((addr_offset++)).1"} ;;
			esac
		set system.@system[-1].hostname='LEDE'
		set system.@system[-1].timezone='UTC'
EOF
  # screen luci app must depend on phicomm-k3screenctrl
  printf 'LUCI_DEPENDS:=+luci-compat +phicomm-k3screenctrl\n' \
    > "$T/feeds/luci/applications/luci-app-k3screenctrl/Makefile"
  printf 'PKG_NAME:=phicomm-k3screenctrl\n' \
    > "$T/feeds/packages/utils/phicomm-k3screenctrl/Makefile"
  echo "$T"
}

fail=0
check() { if [ "$2" = "$3" ]; then echo "  OK   $1"; else echo "  FAIL $1 (expected '$3', got '$2')"; fail=1; fi; }

# ---------------------------------------------------------------- part 1 (master)
echo "=== diy-part1.sh with SOURCE_REF=master ==="
T=$(mk_tree); cd "$T" || exit 1
SOURCE_REF=master bash "$REPO/diy-part1.sh" >"$W/p1m.log" 2>&1; rc=$?
check "exit code" "$rc" "0"
luci_line=$(grep -E '^src-git[[:space:]]+luci' "$T/feeds.conf.default" | wc -l)
check "single luci feed line" "$luci_line" "1"
check "luci branch" "$(grep -oE 'openwrt-[0-9.]+$' <<<"$(grep -E '^src-git[[:space:]]+luci' "$T/feeds.conf.default")")" "openwrt-25.12"
check "helloworld commented" "$(grep -cE '^#[[:space:]]*src-git[[:space:]]+helloworld' "$T/feeds.conf.default")" "1"

# ---------------------------------------------------------------- part 1 (pinned)
echo "=== diy-part1.sh with SOURCE_REF=20251001 ==="
T=$(mk_tree); cd "$T" || exit 1
SOURCE_REF=20251001 bash "$REPO/diy-part1.sh" >"$W/p1t.log" 2>&1; rc=$?
check "exit code" "$rc" "0"
check "luci branch" "$(grep -oE 'openwrt-[0-9.]+$' <<<"$(grep -E '^src-git[[:space:]]+luci' "$T/feeds.conf.default")")" "openwrt-23.05"

# ---------------------------------------------------------------- part 1 idempotent
echo "=== diy-part1.sh is idempotent ==="
T=$(mk_tree); cd "$T" || exit 1
SOURCE_REF=master bash "$REPO/diy-part1.sh" >/dev/null 2>&1
SOURCE_REF=master bash "$REPO/diy-part1.sh" >/dev/null 2>&1; rc=$?
check "exit code (2nd run)" "$rc" "0"
check "single luci line (2nd run)" "$(grep -cE '^src-git[[:space:]]+luci' "$T/feeds.conf.default")" "1"

# ---------------------------------------------------------------- part 2
echo "=== diy-part2.sh ==="
T=$(mk_tree); cd "$T" || exit 1
SOURCE_REF=master bash "$REPO/diy-part2.sh" >"$W/p2.log" 2>&1; rc=$?
check "exit code" "$rc" "0"
check "LAN IP" "$(grep -o '192\.168\.2\.1' "$T/package/base-files/files/bin/config_generate" | head -n1)" "192.168.2.1"
check "old IP gone" "$(grep -c '192\.168\.1\.1' "$T/package/base-files/files/bin/config_generate")" "0"
check "hostname" "$(grep -c "hostname='Phicomm-K3'" "$T/package/base-files/files/bin/config_generate")" "1"
block=$(sed -n '/define Device\/phicomm_k3/,/^endef/p' "$T/target/linux/bcm53xx/image/Makefile")
check "k3screenctrl dropped" "$(printf '%s' "$block" | grep -c 'k3screenctrl')" "0"
check "k3wifi kept" "$(printf '%s' "$block" | grep -c 'k3wifi')" "1"
check "kmod-brcmfmac kept" "$(printf '%s' "$block" | grep -c 'kmod-brcmfmac')" "1"
P="$T/feeds/packages/utils/phicomm-k3screenctrl/patches"
for p in 000-infocenter-uaf.patch 020-port-sh-dsa.patch 030-host-sh-fw4.patch; do
  [ -f "$P/$p" ] && echo "  OK   patch present: $p" || { echo "  FAIL patch missing: $p"; fail=1; }
done
[ -x "$T/package/base-files/files/etc/uci-defaults/99-phicomm-k3" ] \
  && echo "  OK   uci-defaults executable" || { echo "  FAIL uci-defaults missing/not executable"; fail=1; }

# ---------------------------------------------------------------- k3portal files
echo "=== k3portal files installed ==="
for f in \
  etc/config/k3portal \
  etc/init.d/k3portalwatch \
  usr/libexec/k3portal-lib.sh \
  usr/libexec/k3portal-watch \
  usr/bin/k3portal \
  etc/uci-defaults/99-phicomm-k3-portal; do
  if [ -f "$T/package/base-files/files/$f" ]; then
    echo "  OK   portal file present: $f"
  else
    echo "  FAIL portal file missing: $f"; fail=1
  fi
done
for f in \
  etc/init.d/k3portalwatch \
  usr/libexec/k3portal-lib.sh \
  usr/libexec/k3portal-watch \
  usr/bin/k3portal \
  etc/uci-defaults/99-phicomm-k3-portal; do
  if [ -x "$T/package/base-files/files/$f" ]; then
    echo "  OK   portal file executable: $f"
  else
    echo "  FAIL portal file not executable: $f"; fail=1
  fi
done

echo "=== k3portal script syntax ==="
for f in \
  etc/init.d/k3portalwatch \
  usr/libexec/k3portal-lib.sh \
  usr/libexec/k3portal-watch \
  usr/bin/k3portal \
  etc/uci-defaults/99-phicomm-k3-portal; do
  if sh -n "$T/package/base-files/files/$f" 2>/dev/null; then
    echo "  OK   sh -n: $f"
  else
    echo "  FAIL sh -n: $f"; fail=1
  fi
done

echo "=== k3portal CIDR matching ==="
# shellcheck disable=SC1091
. "$T/package/base-files/files/usr/libexec/k3portal-lib.sh"
ci_check() {
  if k3p_cidr_match "$1" "$2"; then got=1; else got=0; fi
  check "match $1 in $2" "$got" "$3"
}
ci_check 10.20.132.5  10.20.132.0/24 1
ci_check 10.20.133.5  10.20.132.0/24 0
ci_check 10.20.131.255 10.20.132.0/24 0
ci_check 10.20.132.255 10.20.132.0/24 1
ci_check 10.20.132.1  10.20.0.0/16  1
ci_check 10.20.132.1  10.20.132.1/32 1
ci_check 999.1.1.1    10.20.132.0/24 0
ci_check 10.20.132.1  10.20.132.0/33 0

echo "=== k3portal defaults / no interception ==="
check "auth_cidr default" "$(grep -o "option auth_cidr '10.20.132.0/24'" "$T/package/base-files/files/etc/config/k3portal" | wc -l)" "1"
for pat in "ipv6='0'" "rebind_protection='0'" "k3portalwatch enable"; do
  if grep -qF "$pat" "$T/package/base-files/files/etc/uci-defaults/99-phicomm-k3-portal"; then
    echo "  OK   portal uci-defaults contains: $pat"
  else
    echo "  FAIL portal uci-defaults missing: $pat"; fail=1
  fi
done
if grep -nE 'redirect|dnat|tproxy' "$T/package/base-files/files/etc/uci-defaults/99-phicomm-k3-portal" \
     "$T/package/base-files/files/usr/libexec/"* \
     "$T/package/base-files/files/usr/bin/k3portal" >/dev/null 2>&1; then
  echo "  FAIL k3portal files must not add HTTP redirect/DNAT/tproxy rules"; fail=1
else
  echo "  OK   no HTTP interception rules in k3portal files"
fi

# ---------------------------------------------------------------- part 2 guards
echo "=== diy-part2.sh fails loudly when a feed is missing ==="
T=$(mk_tree); cd "$T" || exit 1
rm -rf "$T/feeds/packages/utils/phicomm-k3screenctrl"
SOURCE_REF=master bash "$REPO/diy-part2.sh" >"$W/p2f.log" 2>&1; rc=$?
check "exit code" "$rc" "1"
check "error message" "$(grep -c 'does not ship the K3 screen driver' "$W/p2f.log")" "1"

echo "=== diy-part2.sh is idempotent ==="
T=$(mk_tree); cd "$T" || exit 1
SOURCE_REF=master bash "$REPO/diy-part2.sh" >/dev/null 2>&1
SOURCE_REF=master bash "$REPO/diy-part2.sh" >"$W/p2i.log" 2>&1; rc=$?
check "exit code (2nd run)" "$rc" "0"
check "k3screenctrl still absent from block" "$(sed -n '/define Device\/phicomm_k3/,/^endef/p' "$T/target/linux/bcm53xx/image/Makefile" | grep -c k3screenctrl)" "0"

# ---------------------------------------------------------------- part 2 uart1
echo "=== diy-part2.sh UART1_FIX=1 ==="
T=$(mk_tree); cd "$T" || exit 1
mkdir -p "$T/target/linux/bcm53xx/patches-6.18"
UART1_FIX=1 bash "$REPO/diy-part2.sh" >"$W/p2u.log" 2>&1; rc=$?
check "exit code" "$rc" "0"
check "uart1 patch installed" "$(test -f "$T/target/linux/bcm53xx/patches-6.18/906-BCM5301x-uart1.patch" && echo yes || echo no)" "yes"

echo
if [ "$fail" = "0" ]; then echo "===== ALL SMOKE TESTS PASSED ====="; else echo "===== SOME TESTS FAILED ====="; fi
exit "$fail"
