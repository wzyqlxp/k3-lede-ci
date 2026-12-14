#!/usr/bin/env bash
#
# diy-part1.sh  ---  runs BEFORE `./scripts/feeds update -a` in the lede tree
#
#  1. pin the `luci` feed branch so it matches the LEDE source ref
#  2. add extra third-party git feeds (optional)
#  3. print feeds.conf.default for auditability
#
# Environment (all optional):
#   SOURCE_REF          LEDE ref being built (default: master)
#   LUCI_BRANCH_OVERRIDE force a specific luci feed branch
#   ENABLE_HELLOWORLD   "1" -> add fw876/helloworld
#   EXTRA_FEEDS         "name=url,name=url" extra src-git feeds
#
set -euo pipefail

TOP=$(pwd)
FEEDS="$TOP/feeds.conf.default"

SOURCE_REF="${SOURCE_REF:-master}"
ENABLE_HELLOWORLD="${ENABLE_HELLOWORLD:-0}"
EXTRA_FEEDS="${EXTRA_FEEDS:-}"

log() { printf '>>> diy-part1: %s\n' "$*"; }
die() { printf '!!! diy-part1: %s\n' "$*" >&2; exit 1; }

[ -f "$FEEDS" ] || die "$FEEDS not found - run inside the lede tree"
[ -d target/linux ] || die "not a lede tree (target/linux is missing)"

log "SOURCE_REF=$SOURCE_REF"

# ---------------------------------------------------------------------------
# 1. pin the luci feed to the branch that matches the source tree
#
#    master (kernel 6.18, apk, firewall4)  -> luci;openwrt-25.12
#    pinned (kernel 6.6, opkg, firewall)   -> luci;openwrt-23.05
#
#  LuCI must match the firmware flavour, otherwise menu/proto packages
#  are built against the wrong framework and the web UI breaks.
# ---------------------------------------------------------------------------
case "$SOURCE_REF" in
  master|main|HEAD|"") LUCI_BRANCH="openwrt-25.12" ;;
  *)                   LUCI_BRANCH="openwrt-23.05" ;;
esac
LUCI_BRANCH="${LUCI_BRANCH_OVERRIDE:-$LUCI_BRANCH}"

log "pinning luci feed -> $LUCI_BRANCH"
sed -i -E '/^[[:space:]]*#?[[:space:]]*src-git[[:space:]]+luci[[:space:]]/d' "$FEEDS"
printf 'src-git luci https://github.com/coolsnowwolf/luci.git;%s\n' "$LUCI_BRANCH" >> "$FEEDS"
grep -qE "^src-git[[:space:]]+luci[[:space:]]+https://github\.com/coolsnowwolf/luci\.git;${LUCI_BRANCH}$" "$FEEDS" \
  || die "failed to pin the luci feed"

# ---------------------------------------------------------------------------
# 2. extra feeds
#
#  NOTE: `scripts/feeds` scans with `find -mindepth 1 -maxdepth 5`, so a
#  repository whose Makefile sits at its own root (one-package repos such as
#  lwz322/k3screenctrl) can NOT be used as a feed. Those are cloned straight
#  into package/ by diy-part2.sh instead.
# ---------------------------------------------------------------------------
add_feed() {
  local name="$1" url="$2"
  if grep -qE "^[[:space:]]*src-git[[:space:]]+${name}[[:space:]]" "$FEEDS"; then
    log "feed '$name' already present"
    return 0
  fi
  printf 'src-git %s %s\n' "$name" "$url" >> "$FEEDS"
  grep -qE "^[[:space:]]*src-git[[:space:]]+${name}[[:space:]]" "$FEEDS" \
    || die "failed to add feed '$name'"
  log "added feed '$name' -> $url"
}

if [ "$ENABLE_HELLOWORLD" = "1" ]; then
  add_feed helloworld https://github.com/fw876/helloworld.git
else
  # LEDE ships helloworld commented out; keep that explicit and idempotent.
  sed -i -E 's|^([[:space:]]*src-git[[:space:]]+helloworld[[:space:]].*)$|#\1|' "$FEEDS" 2>/dev/null || true
fi

if [ -n "$EXTRA_FEEDS" ]; then
  IFS=',' read -ra _pairs <<< "$EXTRA_FEEDS"
  for _p in "${_pairs[@]}"; do
    [ -n "$_p" ] || continue
    add_feed "${_p%%=*}" "${_p#*=}"
  done
fi

# ---------------------------------------------------------------------------
# 3. audit trail
# ---------------------------------------------------------------------------
echo "=========== feeds.conf.default ==========="
cat "$FEEDS"
echo "=========================================="
log "done"
