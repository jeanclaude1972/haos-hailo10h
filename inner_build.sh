#!/bin/bash
# Runs INSIDE the official HAOS builder container (scripts/enter.sh), cwd /build.
# Builds only the rpi5_64 kernel for the checked-out HAOS tag, then compiles each
# Hailo-10H driver version found under /build/hailo-driver-src/<driver-tag>/ (hailo1x_pci)
# out-of-tree against that exact kernel tree. Output: /build/out/<driver-tag>/.
# Handles both source layouts (linux/pcie/Kbuild up to 5.1.x, root Kbuild from 5.3).
set -euo pipefail
cd /build

make rpi5_64-config
make linux

KDIR=$(ls -d /build/output/build/linux-custom 2>/dev/null || ls -d /build/output/build/linux-[0-9a-f]* | grep -v headers | head -1)
CROSS=/build/output/host/bin/aarch64-buildroot-linux-gnu-
echo "KDIR=$KDIR"

for SRC in /build/hailo-driver-src/*/; do
  TAG=$(basename "$SRC")
  echo "=== building hailo1x_pci $TAG ==="
  if [ -f "$SRC/Kbuild" ]; then
    # 5.3+: one Kbuild at the repo root; the driver is chosen with HAILO_DRIVER.
    BDIR="${SRC%/}"
    make -C "$KDIR" ARCH=arm64 CROSS_COMPILE="$CROSS" M="$BDIR" HAILO_DRIVER=pcie modules
  else
    # up to 5.1.x: per-driver Kbuild in linux/pcie.
    BDIR="${SRC%/}/linux/pcie"
    make -C "$KDIR" ARCH=arm64 CROSS_COMPILE="$CROSS" M="$BDIR" modules
  fi

  KO="$BDIR/hailo1x_pci.ko"
  OUT="/build/out/$TAG"
  mkdir -p "$OUT"
  cp "$KO" "$OUT/"
  cp "$KDIR/Module.symvers" "$OUT/"
  cat "$KDIR/include/config/kernel.release" > "$OUT/kernel.release"
  strings "$KO" | grep '^vermagic=' > "$OUT/vermagic.txt"
  sha256sum "$OUT/hailo1x_pci.ko" > "$OUT/sha256.txt"
  echo "=== BUILD OK: $TAG ==="
  echo "kernel.release: $(cat "$OUT/kernel.release")"
  cat "$OUT/vermagic.txt"
done
