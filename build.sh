#!/usr/bin/env bash
# Build FanchmWrt for CMCC PZ-L8 V2 (FudanMicro FM25LS01 SPI NAND)
# Intended for GitHub Actions ubuntu-22.04, also works on Ubuntu 22.04 / WSL2.
set -euo pipefail

BRANCH="${FANCHMWRT_BRANCH:-fanchmwrt-25.12.7}"
JOBS="${MAKE_JOBS:-$(nproc)}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
SRC="${BUILD_SRC_DIR:-$ROOT/fanchmwrt-src}"
PATCHES="$ROOT/patches"
BDF_COMMIT="f7ad5fee1924efdb5d8b2d1bf95bd3867d22e701"

echo "=== [1/7] Install build dependencies ==="
sudo apt-get update -qq
sudo apt-get install -y -qq build-essential clang flex bison g++ gawk \
  gcc-multilib g++-multilib gettext git libncurses-dev libssl-dev \
  python3 rsync unzip zlib1g-dev file wget curl patch ccache \
  device-tree-compiler libelf-dev libdw-dev

echo "=== [2/7] Fetch FanchmWrt ($BRANCH) ==="
if [ ! -d "$SRC/.git" ]; then
  git clone --depth 1 -b "$BRANCH" https://github.com/fanchmwrt/fanchmwrt.git "$SRC"
fi
cd "$SRC"

echo "=== [3/7] Apply PZ-L8 V2 hardware fixes ==="
# FM25LS01 (ID 0xA5, NAND_ECCREQ(8,512)) must be applied after upstream 435-FM25S01BI3.
cp "$PATCHES/440-FM25LS01.patch" \
   target/linux/generic/backport-6.12/499-v6.12-mtd-spinand-add-support-for-FudanMicro-FM25LS01.patch
# Full ath11k caldata + MAC + regdomain for both radios.
patch -p1 --forward < "$PATCHES/001-pz-l8-caldata.patch"
# Upstream PZ-L8 DTS disables q6v5_wcss + both wifi nodes; enable them.
patch -p1 --forward < "$PATCHES/002-pz-l8-enable-wifi.patch"
# PZ-L8 116M single rootfs partition: skip dual-partition SMEM detection.
patch -p1 --forward < "$PATCHES/003-pz-l8-single-rootfs-upgrade.patch"

echo "=== [4/7] Download PZ-L8 ath11k board data (BDF) ==="
mkdir -p files/lib/firmware/ath11k/IPQ5018/hw1.0 files/lib/firmware/ath11k/QCN6122/hw1.0
curl -fsSL -o files/lib/firmware/ath11k/IPQ5018/hw1.0/board-2.bin \
  "https://raw.githubusercontent.com/openwrt/firmware_qca-wireless/${BDF_COMMIT}/board-cmcc_pz-l8.ipq5018"
curl -fsSL -o files/lib/firmware/ath11k/QCN6122/hw1.0/board-2.bin \
  "https://raw.githubusercontent.com/openwrt/firmware_qca-wireless/${BDF_COMMIT}/board-cmcc_pz-l8.qcn6122"
ls -lh files/lib/firmware/ath11k/*/hw1.0/board-2.bin

echo "=== [5/7] Update feeds ==="
./scripts/feeds update -a
./scripts/feeds install -a
# Upstream FanchmWrt feeds contain a few packages with broken Kconfig DEPENDS
# (self-dependency or select/depends cycle) that make defconfig fail. Drop
# their symlinks; none of them are needed for the PZ-L8 image.
for bad in luci-app-weechat luci-app-fwx-topology dnsdist dnsdist-full snort3 knot-resolver openappid; do
  find package/feeds -maxdepth 3 -type l -name "$bad" -exec rm -f {} + 2>/dev/null || true
done

echo "=== [6/7] Generate .config for cmcc_pz-l8 ==="
cat > .config <<'EOF'
CONFIG_TARGET_qualcommax=y
CONFIG_TARGET_qualcommax_ipq50xx=y
CONFIG_TARGET_qualcommax_ipq50xx_DEVICE_cmcc_pz-l8=y
CONFIG_DEVEL=y
CONFIG_CCACHE=y
EOF
make defconfig

enable_if_exists() {
  local sym="$1"
  if grep -qE "^# ${sym} is not set|^${sym}=" .config; then
    sed -i "s|^# ${sym} is not set|${sym}=y|; s|^${sym}=.*|${sym}=y|" .config
  else
    echo "  [skip] symbol not present in this source tree: $sym"
  fi
}

for pkg in \
  CONFIG_PACKAGE_luci \
  CONFIG_PACKAGE_luci-theme-fanchmwrt \
  CONFIG_PACKAGE_fwxd \
  CONFIG_PACKAGE_kmod-ath11k-ahb \
  CONFIG_PACKAGE_ath11k-firmware-ipq5018-qcn6122 \
  CONFIG_PACKAGE_usteer \
  CONFIG_PACKAGE_luci-app-usteer \
  CONFIG_PACKAGE_luci-i18n-base-zh-cn \
  CONFIG_PACKAGE_zram-swap ; do
  enable_if_exists "$pkg"
done

# Prefer full wpad-mbedtls (mesh / 1905 / SAE) over wpad-basic-mbedtls.
if grep -qE '^# CONFIG_PACKAGE_wpad-mbedtls is not set|^CONFIG_PACKAGE_wpad-mbedtls=' .config; then
  enable_if_exists CONFIG_PACKAGE_wpad-mbedtls
  sed -i 's/^CONFIG_PACKAGE_wpad-basic-mbedtls=y/# CONFIG_PACKAGE_wpad-basic-mbedtls is not set/' .config
else
  enable_if_exists CONFIG_PACKAGE_wpad-basic-mbedtls
fi

make defconfig
if ! grep -q '^CONFIG_TARGET_qualcommax_ipq50xx_DEVICE_cmcc_pz-l8=y' .config; then
  echo "ERROR: PZ-L8 device target not selected in .config" >&2
  grep '^CONFIG_TARGET' .config | head -30 >&2
  exit 1
fi
echo "Key config:"
grep -E '^CONFIG_TARGET_.*pz-l8|^CONFIG_PACKAGE_(wpad|ath11k-firmware|luci-theme-fanchmwrt|fwxd)' .config || true

echo "=== [7/7] Build with $JOBS jobs ==="
make -j"$JOBS"

echo "=== DONE: firmware images ==="
ls -lh bin/targets/qualcommax/ipq50xx/*cmcc_pz-l8*
sha256sum bin/targets/qualcommax/ipq50xx/*cmcc_pz-l8* || true
echo
echo "Flash *squashfs-sysupgrade.bin on the current OpenWrt 116M single-partition PZ-L8."
echo "Keep a backup of /lib/firmware/ath11k/*/hw1.0/board-2.bin and mtd13 (ART) before flashing."
