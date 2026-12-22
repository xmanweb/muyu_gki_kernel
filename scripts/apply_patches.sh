#!/usr/bin/env bash
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:?KERNEL_DIR must be set (path to synced repo root)}"
REPO_DIR="${REPO_DIR:?REPO_DIR must be set (path to muyu-gki-kernel repo)}"
BAKASU_REPO="${BAKASU_REPO:-https://github.com/Baka-SU/BakaSU.git}"
BAKASU_REF="${BAKASU_REF:-}"
ENABLE_SUSFS="${ENABLE_SUSFS:-false}"
ENABLE_DROIDSPACES="${ENABLE_DROIDSPACES:-true}"
DROIDSPACES_KABI_SLOTS="${DROIDSPACES_KABI_SLOTS:-6_7_8}"
LOCALVERSION_SUFFIX="${LOCALVERSION_SUFFIX:-}"

COMMON_DIR="$KERNEL_DIR/common"
FRAGMENT="$COMMON_DIR/muyu_defconfig.fragment"

[ -d "$COMMON_DIR/drivers" ] || { echo "ERROR: $COMMON_DIR/drivers not found" >&2; exit 1; }

retry() {
  local n=0
  until [ "$n" -ge 5 ]; do
    "$@" && return 0
    n=$((n + 1))
    echo "[!] retry $n/5 failed for: $*" >&2
    sleep 5
  done
  return 1
}

: > "$FRAGMENT"

append_fragment() {
  local src="$1"
  grep -E '^(CONFIG_[A-Z0-9_]+=(y|m|n|"[^"]*")|# CONFIG_[A-Z0-9_]+ is not set)$' "$src" >> "$FRAGMENT"
}

echo "=== 1. Integrate BakaSU ==="
# 1. 清理旧残留（兼容之前可能的 symlink 或目录）
rm -rf "$KERNEL_DIR/BakaSU" "$COMMON_DIR/drivers/kernelsu"
[ -L "$COMMON_DIR/drivers/kernelsu" ] && rm -f "$COMMON_DIR/drivers/kernelsu"

# 2. 完整克隆最新 BakaSU（保留原版完整克隆逻辑，不改浅克隆）
BAKASU_REF="${BAKASU_REF:-main}"
retry git clone -b "$BAKASU_REF" "$BAKASU_REPO" "$KERNEL_DIR/BakaSU"
git -C "$KERNEL_DIR/BakaSU" rev-parse HEAD
git -C "$KERNEL_DIR/BakaSU" log -1 --oneline --decorate

KSU_COUNT=$(git -C "$KERNEL_DIR/BakaSU" rev-list --count HEAD)
KSU_SHA_SHORT=$(git -C "$KERNEL_DIR/BakaSU" rev-parse --short=8 HEAD)
echo "BakaSU commit count=$KSU_COUNT sha=$KSU_SHA_SHORT"

# 3. 先实体拷贝（不用 symlink），再查 Kbuild 并跑注入与断言
KSU_DRV_DIR="$COMMON_DIR/drivers/kernelsu"
cp -a "$KERNEL_DIR/BakaSU/kernel" "$KSU_DRV_DIR"
cp -a "$KERNEL_DIR/BakaSU/uapi" "$KSU_DRV_DIR/uapi"

grep -nE "VERSION|CODE|174f3348|30701|353" "$KSU_DRV_DIR/Kbuild" | head -n 40 || true

if [ -f "$KSU_DRV_DIR/Kbuild" ]; then
  KBUILD_PATH="$KSU_DRV_DIR/Kbuild" KSU_DRV_DIR="$KSU_DRV_DIR" KSU_COUNT="$KSU_COUNT" KSU_SHA_SHORT="$KSU_SHA_SHORT" python3 - <<'PYEOF'
import os
from pathlib import Path
import re

kbuild = Path(os.environ["KBUILD_PATH"])
drv_dir = Path(os.environ["KSU_DRV_DIR"])
ksu_count = os.environ["KSU_COUNT"]
ksu_sha_short = os.environ["KSU_SHA_SHORT"]
text = kbuild.read_text()

for flag in (
    "ccflags-y += -I$(srctree)/$(src) -I$(srctree)/$(src)/include",
    "ccflags-y += -I$(src) -I$(src)/include",
):
    if flag not in text:
        text = flag + "\n" + text

if "LOCAL_GIT_EXISTS" in text and "KSU_SRC" in text:
    text = text.replace("ifeq ($(LOCAL_GIT_EXISTS),0)", "ifeq (0,1)")

# 防止 Kleaf/Bazel 沙箱里 $(shell cd $(KSU_SRC); $(GIT_BIN) rev-list --count HEAD) 拿不到完整计数
text, count_subs = re.subn(
    r'KSU_LOCAL_VERSION\s*:=\s*\$\(shell[^\n]+\)',
    f'KSU_LOCAL_VERSION := {ksu_count}',
    text,
)
if count_subs == 0:
    raise SystemExit("ERROR: KSU_LOCAL_VERSION shell line not found in Kbuild")

# 若 Kbuild 存在 KSU_COMMIT_SHA 的 shell 推导，同步注入短哈希；不存在则保持原样
text = re.sub(
    r'KSU_COMMIT_SHA\s*:=\s*\$\(shell[^\n]+\)',
    f'KSU_COMMIT_SHA := {ksu_sha_short}',
    text,
)

kbuild.write_text(text)

runner_mk = drv_dir / "tools" / "code_generation" / "preinit_runner" / "preinit_runner.mk"
if not runner_mk.is_file():
    raise SystemExit(f"ERROR: missing {runner_mk}")

rm_text = runner_mk.read_text()
inc_needle = "$(KSU_SRC)/include"
if inc_needle not in rm_text:
    raise SystemExit(f"ERROR: {inc_needle} not found in {runner_mk}")

if "-I$(KSU_SRC) " not in rm_text and not re.search(r'-I\$\(KSU_SRC\)(?:\s|\\|$)', rm_text):
    rm_text, count = re.subn(
        r'(\$\(KSU_SRC\)/include)([^\n]*)',
        r'\1 -I$(KSU_SRC)\2',
        rm_text,
        count=1,
    )
    if count == 0:
        raise SystemExit(f"ERROR: failed to inject -I$(KSU_SRC) into {runner_mk}")

if "$(KSU_SRC)/uapi/*.h" not in rm_text:
    rm_text, dep_count = re.subn(
        r'(\$\(KSU_SRC\)/include/uapi/\*\.h)',
        r'\1 $(KSU_SRC)/uapi/*.h',
        rm_text,
        count=1,
    )
    if dep_count == 0:
        raise SystemExit(f"ERROR: failed to append $(KSU_SRC)/uapi/*.h dep in {runner_mk}")

runner_mk.write_text(rm_text)
print(f"[OK] Patched Kbuild (KSU_LOCAL_VERSION={ksu_count}) and preinit_runner.mk with -I$(KSU_SRC) and uapi/*.h deps")
PYEOF
  grep -nE "KSU_RUNNER_CFLAGS|KSU_SRC" "$KSU_DRV_DIR/tools/code_generation/preinit_runner/preinit_runner.mk" | head -n 20
fi

if ! grep -q 'drivers/kernelsu/Kconfig' "$COMMON_DIR/drivers/Kconfig"; then
  sed -i '/endmenu/i source "drivers/kernelsu/Kconfig"' "$COMMON_DIR/drivers/Kconfig"
fi
if ! grep -q 'CONFIG_KSU' "$COMMON_DIR/drivers/Makefile"; then
  echo 'obj-$(CONFIG_KSU) += kernelsu/' >> "$COMMON_DIR/drivers/Makefile"
fi
echo "CONFIG_KSU=y" >> "$FRAGMENT"


if [ "$ENABLE_SUSFS" = "true" ]; then
  echo "=== 2. Apply SUSFS (gki-android14-6.1) ==="
  rm -rf "$KERNEL_DIR/susfs4ksu"
  retry git clone --depth=1 -b gki-android14-6.1 \
    https://gitlab.com/simonpunk/susfs4ksu.git "$KERNEL_DIR/susfs4ksu"

  cp -v "$KERNEL_DIR/susfs4ksu/kernel_patches/fs/"* "$COMMON_DIR/fs/"
  cp -v "$KERNEL_DIR/susfs4ksu/kernel_patches/include/linux/"* "$COMMON_DIR/include/linux/"

  (
    cd "$COMMON_DIR"
    patch -p1 --forward --batch --fuzz=3 < "$KERNEL_DIR/susfs4ksu/kernel_patches/50_add_susfs_in_gki-android14-6.1.patch" || true

    if [ -f fs/namespace.c.rej ]; then
      python3 - <<'PYEOF'
from pathlib import Path
rej = Path("fs/namespace.c.rej").read_text()
if "susfs_def.h" in rej and "CL_COPY_MNT_NS" in rej and rej.count("@@ ") == 1:
    src = Path("fs/namespace.c").read_text()
    if "susfs_def.h" not in src:
        anchor1 = '#include "internal.h"\n'
        assert anchor1 in src, "anchor1 missing in fs/namespace.c"
        src = src.replace(anchor1, anchor1 + '#ifdef CONFIG_KSU_SUSFS\n#include <linux/susfs_def.h>\n#endif // #ifdef CONFIG_KSU_SUSFS\n', 1)
    if "#define CL_COPY_MNT_NS" not in src:
        anchor2 = '/* Maximum number of mounts in a mount namespace */\n'
        assert anchor2 in src, "anchor2 missing in fs/namespace.c"
        block2 = (
            '#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n'
            'extern bool susfs_is_current_ksu_domain(void);\n'
            'extern struct static_key_true susfs_is_sdcard_android_data_not_decrypted;\n\n'
            '#define CL_COPY_MNT_NS BIT(25) /* used by copy_mnt_ns() */\n'
            '#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n\n'
        )
        src = src.replace(anchor2, block2 + anchor2, 1)
    Path("fs/namespace.c").write_text(src)
    Path("fs/namespace.c.rej").unlink()
    print("[OK] Healed fs/namespace.c #include/extern header hunk")
PYEOF
    fi

    if [ -f fs/proc/base.c.rej ]; then
      python3 - <<'PYEOF'
from pathlib import Path
rej = Path("fs/proc/base.c.rej").read_text()
if "susfs_def.h" in rej and rej.count("@@ ") == 1:
    src = Path("fs/proc/base.c").read_text()
    if "susfs_def.h" not in src:
        anchor = '#include "internal.h"\n'
        assert anchor in src, "anchor missing in fs/proc/base.c"
        block = (
            '#if defined(CONFIG_KSU_SUSFS_SUS_MAP) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)\n'
            '#include <linux/susfs_def.h>\n'
            '#endif // #if defined(CONFIG_KSU_SUSFS_SUS_MAP) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)\n'
        )
        src = src.replace(anchor, block + anchor, 1)
    Path("fs/proc/base.c").write_text(src)
    Path("fs/proc/base.c.rej").unlink()
    print("[OK] Healed fs/proc/base.c #include header hunk")
PYEOF
    fi

    if find . -name '*.rej' | grep -q .; then
      echo "ERROR: SUSFS patch produced unresolved .rej files:" >&2
      find . -name '*.rej' >&2
      exit 1
    fi
  )

  append_fragment "$REPO_DIR/configs/susfs.fragment"
fi

if [ "$ENABLE_DROIDSPACES" = "true" ]; then
  echo "=== 3. Apply Droidspaces-OSS SYSVIPC kABI Patch & Config ==="
  rm -rf "$KERNEL_DIR/Droidspaces-OSS"
  retry git clone --depth=1 -b main \
    https://github.com/ravindu644/Droidspaces-OSS.git "$KERNEL_DIR/Droidspaces-OSS"

  KABI_PATCH="$KERNEL_DIR/Droidspaces-OSS/Documentation/resources/kernel-patches/GKI/below-kernel-6.12/001.GKI-below-6.12-fix_sysvipc_kabi_${DROIDSPACES_KABI_SLOTS}.patch"
  [ -f "$KABI_PATCH" ] || { echo "ERROR: missing $KABI_PATCH" >&2; exit 1; }
  echo "[*] Applying Droidspaces kABI patch: $(basename "$KABI_PATCH")"

  (
    cd "$COMMON_DIR"
    patch -p1 --forward --batch < "$KABI_PATCH"
    if find . -name '*.rej' | grep -q .; then
      echo "ERROR: Droidspaces kABI patch produced .rej files:" >&2
      find . -name '*.rej' >&2
      exit 1
    fi
  )

  append_fragment "$REPO_DIR/configs/droidspaces.fragment"
fi

echo "=== 4. Disable MODULE_SIG_PROTECT & Clean LOCALVERSION ==="
{
  echo "# CONFIG_MODULE_SIG_PROTECT is not set"
  echo "# CONFIG_LOCALVERSION_AUTO is not set"
  if [ -n "$LOCALVERSION_SUFFIX" ]; then
    echo "CONFIG_LOCALVERSION=\"${LOCALVERSION_SUFFIX}\""
  fi
} >> "$FRAGMENT"

if [ -f "$COMMON_DIR/scripts/setlocalversion" ]; then
  sed -i 's/-maybe-dirty//g; s/ -dirty//g; s/-dirty//g' "$COMMON_DIR/scripts/setlocalversion"
fi
if [ -f "$KERNEL_DIR/build/kernel/kleaf/impl/stamp.bzl" ]; then
  sed -i 's/-maybe-dirty//g' "$KERNEL_DIR/build/kernel/kleaf/impl/stamp.bzl"
fi

if [ -f "$COMMON_DIR/build.config.gki.aarch64" ]; then
  COMMIT_EPOCH="$(git -C "$COMMON_DIR" log -1 --format=%ct 2>/dev/null || date +%s)"
  COMMIT_DATE="$(TZ=UTC date -d "@${COMMIT_EPOCH}" '+%a %b %e %H:%M:%S UTC %Y' 2>/dev/null || date -u)"
  if ! grep -q 'KBUILD_BUILD_TIMESTAMP' "$COMMON_DIR/build.config.gki.aarch64"; then
    printf '\nexport SOURCE_DATE_EPOCH=%q\nexport KBUILD_BUILD_TIMESTAMP=%q\n' \
      "$COMMIT_EPOCH" "$COMMIT_DATE" >> "$COMMON_DIR/build.config.gki.aarch64"
  fi
fi

echo "=== Final muyu_defconfig.fragment ==="
cat "$FRAGMENT"
