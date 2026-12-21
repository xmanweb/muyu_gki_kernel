#!/usr/bin/env bash
# Post-build verification gate: validates final .config options, kABI guards,
# and built Image banner before packaging AnyKernel3.
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:?KERNEL_DIR must be set}"
REPO_DIR="${REPO_DIR:?REPO_DIR must be set}"
ENABLE_SUSFS="${ENABLE_SUSFS:-false}"
ENABLE_DROIDSPACES="${ENABLE_DROIDSPACES:-true}"

IMAGE="$KERNEL_DIR/bazel-bin/common/kernel_aarch64/Image"
if [ ! -f "$IMAGE" ]; then
  echo "ERROR: Built kernel Image not found at $IMAGE" >&2
  exit 1
fi

CONFIG_FILE="$KERNEL_DIR/bazel-bin/common/kernel_aarch64_config/out_dir/.config"
if [ ! -f "$CONFIG_FILE" ]; then
  CONFIG_FILE="$(find "$KERNEL_DIR/bazel-bin/common" -maxdepth 4 -name '.config' -type f 2>/dev/null | head -n1 || true)"
fi
if [ -z "$CONFIG_FILE" ] || [ ! -f "$CONFIG_FILE" ]; then
  echo "ERROR: Built .config not found under $KERNEL_DIR/bazel-bin/common" >&2
  exit 1
fi

echo "Using Image:  $IMAGE ($(du -h "$IMAGE" | cut -f1))"
echo "Using Config: $CONFIG_FILE"

check_fragment() {
  local frag="$1"
  local missing=0
  while IFS= read -r line; do
    case "$line" in
      CONFIG_*=y|CONFIG_*=m)
        if ! grep -Fxq "$line" "$CONFIG_FILE"; then
          echo "ERROR: Missing expected config in final .config: $line" >&2
          missing=1
        fi
        ;;
      "# CONFIG_"*" is not set")
        if ! grep -Fxq "$line" "$CONFIG_FILE"; then
          echo "ERROR: Expected disabled config not honored in final .config: $line" >&2
          missing=1
        fi
        ;;
    esac
  done < "$frag"
  return "$missing"
}

FAIL=0
if ! grep -Fxq "CONFIG_KSU=y" "$CONFIG_FILE"; then
  echo "ERROR: CONFIG_KSU=y not set in final .config" >&2
  FAIL=1
fi

if [ "$ENABLE_SUSFS" = "true" ]; then
  check_fragment "$REPO_DIR/configs/susfs.fragment" || FAIL=1
fi

if [ "$ENABLE_DROIDSPACES" = "true" ]; then
  check_fragment "$REPO_DIR/configs/droidspaces.fragment" || FAIL=1
  echo "=== Droidspaces Networking Check ==="
  for opt in \
    CONFIG_NETFILTER_XT_MATCH_ADDRTYPE=y \
    CONFIG_IP6_NF_NAT=y \
    CONFIG_IP6_NF_TARGET_MASQUERADE=y \
    CONFIG_MACVLAN=y \
    CONFIG_IP_SET=y; do
    if grep -Fxq "$opt" "$CONFIG_FILE"; then
      echo "[OK] $opt"
    else
      echo "[MISSING] $opt" >&2
      FAIL=1
    fi
  done
fi

# kABI safety guard: ensure ABI-breaking cgroup/sched options stayed OFF
for forbidden in CONFIG_CFS_BANDWIDTH=y CONFIG_CGROUP_PIDS=y; do
  if grep -Fxq "$forbidden" "$CONFIG_FILE"; then
    echo "ERROR: Forbidden kABI-breaking option enabled: $forbidden" >&2
    FAIL=1
  fi
done

if [ "$FAIL" -ne 0 ]; then
  echo "ERROR: Config verification failed!" >&2
  exit 1
fi

echo "=== Built Kernel Banner ==="
strings "$IMAGE" | grep -m1 "Linux version " || true
echo "[OK] All config assertions and kABI guards passed."