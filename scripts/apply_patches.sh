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
rm -rf "$KERNEL_DIR/BakaSU" "$COMMON_DIR/drivers/kernelsu"
if [ -n "$BAKASU_REF" ]; then
  retry git clone --depth=1 -b "$BAKASU_REF" "$BAKASU_REPO" "$KERNEL_DIR/BakaSU"
else
  retry git clone --depth=1 "$BAKASU_REPO" "$KERNEL_DIR/BakaSU"
fi

if [ ! -d "$KERNEL_DIR/BakaSU/kernel" ]; then
  echo "ERROR: $KERNEL_DIR/BakaSU/kernel directory not found" >&2
  exit 1
fi
if [ ! -d "$KERNEL_DIR/BakaSU/uapi" ]; then
  echo "ERROR: $KERNEL_DIR/BakaSU/uapi directory not found" >&2
  exit 1
fi

cp -a "$KERNEL_DIR/BakaSU/kernel" "$COMMON_DIR/drivers/kernelsu"
cp -a "$KERNEL_DIR/BakaSU/uapi" "$COMMON_DIR/drivers/kernelsu/uapi"

KSU_COUNT="$(git -C "$KERNEL_DIR/BakaSU" rev-list --count HEAD 2>/dev/null || echo 3600)"
KSU_VER=$((30000 + KSU_COUNT))
KSU_TAG="$(git -C "$KERNEL_DIR/BakaSU" describe --tags --abbrev=0 2>/dev/null || echo v4.0.0)"

KSU_DRV_DIR="$COMMON_DIR/drivers/kernelsu"
if [ -f "$KSU_DRV_DIR/Kbuild" ]; then
  sed -i "s/^KSU_VERSION_FALLBACK := .*/KSU_VERSION_FALLBACK := ${KSU_VER}/" "$KSU_DRV_DIR/Kbuild" || true
  sed -i "s/^KSU_VERSION_TAG_FALLBACK := .*/KSU_VERSION_TAG_FALLBACK := ${KSU_TAG}/" "$KSU_DRV_DIR/Kbuild" || true

  KBUILD_PATH="$KSU_DRV_DIR/Kbuild" KSU_DRV_DIR="$KSU_DRV_DIR" python3 - <<'PYEOF'
import os
from pathlib import Path
import re

kbuild = Path(os.environ["KBUILD_PATH"])
drv_dir = Path(os.environ["KSU_DRV_DIR"])
text = kbuild.read_text()

text = re.sub(r'(?m)^KSU_SRC\s*:=.*$', 'KSU_SRC := $(srctree)/$(src)', text)
text = re.sub(r'(?m)^KSU_ROOT\s*:=.*$', 'KSU_ROOT := $(srctree)/$(src)', text)

lines = text.splitlines(keepends=True)
filtered = []
skip_depth = 0
for line in lines:
    if skip_depth > 0:
        skip_depth += line.count("(") - line.count(")")
        if skip_depth <= 0:
            skip_depth = 0
        continue
    if re.search(r'\$\((?:error|warning|info)\b[^\n]*(?:submodule|BakaSU|KSU_SRC)', line, re.I):
        skip_depth = line.count("(") - line.count(")")
        if skip_depth < 0:
            skip_depth = 0
        continue
    if "You should use BakaSU as a git submodule" in line or "Can't find BakaSU git submodule" in line:
        continue
    filtered.append(line)

text = "".join(filtered)

inc_block = (
    'ccflags-y += -I$(srctree)/$(src) -I$(obj) -I$(srctree)/$(src)/uapi\n'
    'export KSU_UAPI_INC := -I$(srctree)/$(src) -I$(obj)\n'
)
if "KSU_UAPI_INC" not in text:
    text = inc_block + text

kbuild.write_text(text)

# Patch all Makefiles/Kbuilds/scripts under preinit so runner.c sees uapi/
preinit_dir = drv_dir / "preinit"
if preinit_dir.is_dir():
    for path in preinit_dir.rglob("*"):
        if not path.is_file():
            continue
        if path.name in ("Makefile", "Kbuild") or path.suffix == ".sh":
            p_text = path.read_text(errors="ignore")
            updated = p_text
            if path.suffix == ".sh":
                if "-I" not in updated and ("$CC" in updated or "clang" in updated or "gcc" in updated):
                    updated = re.sub(
                        r'(?m)^((?:CC|CLANG|HOSTCC|[^\n=]*CC)[^\n]*)$',
                        r'\1 -I"$(dirname "$0")/../.." -I"$(dirname "$0")/.."',
                        updated,
                    )
            else:
                extra = "-I$(src)/../.. -I$(srctree)/$(src)/../.. -I$(CURDIR)/../.."
                if extra not in updated:
                    updated = (
                        f"ccflags-y += {extra}\n"
                        f"KBUILD_CFLAGS += {extra}\n"
                        f"EXTRA_CFLAGS += {extra}\n"
                        + updated
                    )
            if updated != p_text:
                path.write_text(updated)

# Guard missing ksu_cred in policy/allowlist.c if upstream snapshot omitted it
allowlist = drv_dir / "policy" / "allowlist.c"
if allowlist.is_file():
    al_text = allowlist.read_text()
    has_def = any(
        re.search(r'\bksu_cred\b\s*=', p.read_text(errors="ignore"))
        for p in drv_dir.rglob("*.c")
        if p != allowlist
    )
    if "ksu_cred" in al_text and not has_def and "BAKASU_KSU_CRED_SHIM" not in al_text:
        shim = (
            "\n/* BAKASU_KSU_CRED_SHIM: fallback when upstream omits ksu_cred */\n"
            "static const struct cred *ksu_cred __maybe_unused;\n"
        )
        al_text = re.sub(r'(?m)^(#include[^\n]*\n)(?!#include)', r'\1' + shim, al_text, count=1)
        allowlist.write_text(al_text)
PYEOF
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
