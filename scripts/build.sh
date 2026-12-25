#!/usr/bin/env bash
# SM8550 sm8550-main android13-5.15.227 + SukiSU-Nova + (可选)SUSFS + KPM
set -euo pipefail

: "${WITH_SUSFS:=1}"
: "${SUKI_VERSION:=35204}"
: "${KSU_PKG:=com.sukisu.nova}"
: "${LINE_CHANGES:=1}"
: "${WORK:=$PWD/work}"
: "${OUT:=$PWD/out}"

SRC_REPO="https://github.com/LineageOS/android_kernel_xiaomi_sm8550.git"
SRC_BRANCH="lineage-24.0"
SUSFS_REPO="https://gitlab.com/simonpunk/susfs4ksu.git"
SUSFS_BRANCH="gki-android13-5.15"
KSU_REPO="https://github.com/SukiSU-Nova/SukiSU-Nova.git"
AK3_REPO="https://github.com/Numbersf/AnyKernel3.git"
CLANG_VERSION="r450784e"

mkdir -p "$OUT"
log(){ printf '\n\033[1;32m=== %s ===\033[0m\n' "$*"; }

log "1/7 源码 $SRC_REPO@$SRC_BRANCH"
if [ ! -d "$WORK/src/.git" ]; then
  mkdir -p "$WORK"
  git clone --depth 1 -b "$SRC_BRANCH" "$SRC_REPO" "$WORK/src"
fi
KERNEL_DIR="$WORK/src"
grep -qE '^SUBLEVEL = 227' "$KERNEL_DIR/Makefile" || { echo "SUBLEVEL != 227"; exit 1; }

log "2/7 SukiSU-Nova"
KSU_BRANCH="main"
[ "$WITH_SUSFS" = "1" ] && KSU_BRANCH="builtin"
[ -d "$WORK/ksu" ] || git clone --depth 1 -b "$KSU_BRANCH" "$KSU_REPO" "$WORK/ksu"
rm -rf "$KERNEL_DIR/drivers/kernelsu"
mkdir -p "$KERNEL_DIR/drivers/kernelsu"
cp -a "$WORK/ksu/kernel/." "$KERNEL_DIR/drivers/kernelsu/"
if [ -d "$WORK/ksu/uapi" ] && [ ! -L "$WORK/ksu/uapi" ]; then
  rm -rf "$KERNEL_DIR/drivers/kernelsu/include/uapi"
  mkdir -p "$KERNEL_DIR/drivers/kernelsu/include"
  cp -a "$WORK/ksu/uapi" "$KERNEL_DIR/drivers/kernelsu/include/uapi"
fi
# builtin 分支: kernel/include/uapi 本身就是真实目录；确认 include/uapi/*.h 可被 #include 找到
if [ ! -f "$KERNEL_DIR/drivers/kernelsu/include/uapi/app_profile.h" ]; then
  if [ -d "$WORK/ksu/kernel/include/uapi" ]; then
    cp -a "$WORK/ksu/kernel/include/uapi" "$KERNEL_DIR/drivers/kernelsu/include/uapi"
  fi
fi
[ -f "$KERNEL_DIR/drivers/kernelsu/include/uapi/app_profile.h" ] || { echo "缺少 ksu uapi 头文件"; exit 1; }
grep -q 'kernelsu' "$KERNEL_DIR/drivers/Makefile" || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KERNEL_DIR/drivers/Makefile"
grep -q 'drivers/kernelsu/Kconfig' "$KERNEL_DIR/drivers/Kconfig" || printf '\nsource "drivers/kernelsu/Kconfig"\n' >> "$KERNEL_DIR/drivers/Kconfig"

KB=""
for cand in "$KERNEL_DIR/drivers/kernelsu/Kbuild" "$KERNEL_DIR/drivers/kernelsu/Makefile"; do
  [ -f "$cand" ] && KB="$cand" && break
done
[ -n "$KB" ] || { echo "找不到 KernelSU Kbuild/Makefile"; exit 1; }
if [ "$SUKI_VERSION" != "auto" ] && grep -q '^VERSION_BASE' "$KB"; then
  # 手动锁定版本号（需与管理器 APK versionCode 一致）
  sed -i "s/^VERSION_BASE.*/VERSION_BASE    := ${SUKI_VERSION}/" "$KB"
  sed -i "s/^VERSION_OFFSET.*/VERSION_OFFSET  := 0/" "$KB"
  sed -i "s/^\(KSU_VERSION *:=\).*/\1 ${SUKI_VERSION}/" "$KB"
  echo "KSU_VERSION pinned to ${SUKI_VERSION}"
else
  echo "KSU_VERSION=auto -> 使用上游 Makefile 的版本计算（跟随最新提交）"
fi
if grep -q '^KSU_PACKAGE_NAME' "$KB"; then
  sed -i "s|^KSU_PACKAGE_NAME.*|KSU_PACKAGE_NAME := ${KSU_PKG}|" "$KB"
else
  printf '\nKSU_PACKAGE_NAME := %s\n' "$KSU_PKG" >> "$KB"
fi

log "3/7 SUSFS"
if [ "$WITH_SUSFS" = "1" ]; then
  [ -d "$WORK/susfs" ] || git clone --depth 1 -b "$SUSFS_BRANCH" "$SUSFS_REPO" "$WORK/susfs"
  P="$WORK/susfs/kernel_patches/50_add_susfs_in_${SUSFS_BRANCH}.patch"
  cp -a "$WORK/susfs/kernel_patches/fs/." "$KERNEL_DIR/fs/"
  cp -a "$WORK/susfs/kernel_patches/include/linux/." "$KERNEL_DIR/include/linux/"
  ( cd "$KERNEL_DIR" && patch -p1 --forward < "$P" ) || echo "SUSFS patch partial"
  # 227 的 vfs_statx 多了一行 `if (error) goto out_path;`，补丁 hunk#5 被拒。
  # 这里手工 rebase 该 hunk：getname_flags + filename_lookup + SUS_KSTAT 分支。
  python3 - "$KERNEL_DIR/fs/stat.c" <<'PY2'
import sys
p = sys.argv[1]
s = open(p).read()
if 'fname = getname_flags' in s:
    print('stat.c: hunk already applied')
    sys.exit(0)
old = """retry:
\terror = user_path_at(dfd, filename, lookup_flags, &path);
\tif (error)
\t\tgoto out;

\terror = vfs_getattr(&path, stat, request_mask, flags);
\tif (error)
\t\tgoto out_path;
\tstat->mnt_id = real_mount(path.mnt)->mnt_id;
"""
new = """retry:
#ifdef CONFIG_KSU_SUSFS
\tfname = getname_flags(filename, lookup_flags, NULL);

\tif (likely(susfs_is_current_proc_no_su()))
\t\tgoto orig_flow;

\tif (static_branch_likely(&ksu_su_compat_enabled)) {
\t\tif (unlikely(__ksu_is_allow_uid_for_current(current_uid().val)))
\t\t\tksu_handle_stat(&dfd, &fname, &flags);
\t}

orig_flow:
\terror = filename_lookup(dfd, fname, lookup_flags, &path, NULL);
\tputname(fname);
#else
\terror = user_path_at(dfd, filename, lookup_flags, &path);
#endif
\tif (error)
\t\tgoto out;

\terror = vfs_getattr(&path, stat, request_mask, flags);
\tif (error)
\t\tgoto out_path;
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
\tif (stat->result_mask & (STATX_SUS_KSTAT_FUSE | STATX_SUS_KSTAT)) {
\t\tstat->result_mask &= ~(STATX_SUS_KSTAT_FUSE | STATX_SUS_KSTAT);
\t\tgoto bypass_orig_flow;
\t}
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
\tstat->mnt_id = real_mount(path.mnt)->mnt_id;
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
bypass_orig_flow:
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
"""
if old not in s:
    print('stat.c: expected context not found, skipping manual hunk')
    sys.exit(0)
s = s.replace(old, new)
open(p, 'w').write(s)
print('stat.c: manual hunk#5 applied')
PY2
fi

log "4/7 defconfig"
CFG="$KERNEL_DIR/arch/arm64/configs/gki_defconfig"
cat >> "$CFG" <<'EOF'
# CONFIG_DEBUG_INFO_BTF is not set

CONFIG_KSU=y
CONFIG_KSU_FEATURE_ADBROOT=y
CONFIG_KPM=y
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_SPOOF_UNAME=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_OPEN_REDIRECT=y
CONFIG_KSU_SUSFS_SUS_MAP=y
CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER=y
EOF
if [ "$LINE_CHANGES" = "1" ]; then
  sed -i 's/^CONFIG_DEFAULT_TCP_CONG=.*/CONFIG_DEFAULT_TCP_CONG="bbr"/' "$CFG" || true
  sed -i 's/^CONFIG_ZRAM_DEF_COMP=.*/CONFIG_ZRAM_DEF_COMP="lzo-rle"/' "$CFG" || true
  sed -i 's/^CONFIG_ZSMALLOC=y/CONFIG_ZSMALLOC=m/' "$CFG" || true
fi
for f in "$KERNEL_DIR"/build.config*; do
  [ -f "$f" ] && sed -i 's/check_defconfig/true/g' "$f" || true
done

log "5/7 编译"
export ARCH=arm64 LLVM=1
export KBUILD_BUILD_USER="runner"
export KBUILD_BUILD_HOST="runnervmdxvd2"
export KBUILD_BUILD_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
export KCFLAGS="-D__ANDROID_COMMON_KERNEL__ -Wno-unused-variable"

CLANG_DIR="$WORK/clang-r450784e"
if [ ! -x "$CLANG_DIR/bin/clang" ]; then
  echo "下载 Android clang r450784e (prebuilt, googlesource archive)..."
  mkdir -p "$CLANG_DIR"
  if command -v curl >/dev/null 2>&1 && curl -fsSL -o "$WORK/clang.tar.gz" \
      "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/master-kernel-build-2022/clang-r450784e.tar.gz"; then
    tar xzf "$WORK/clang.tar.gz" -C "$CLANG_DIR"
  else
    echo "!! 下载 clang 失败"; exit 1
  fi
fi
if [ ! -x "$CLANG_DIR/bin/clang" ] || [ ! -x "$CLANG_DIR/bin/ld.lld" ]; then
  echo "!! clang 工具链不完整"; exit 1
fi
export PATH="$CLANG_DIR/bin:$PATH"
export LD_LIBRARY_PATH="${CLANG_DIR}/lib:${LD_LIBRARY_PATH:-}"
echo "clang: $(clang --version | head -1)"

cd "$KERNEL_DIR"
make O="$WORK/out" gki_defconfig
make O="$WORK/out" -j"$(nproc)" Image 2>&1 | tee "$OUT/build.log"
IMAGE="$(find "$WORK/out" -name Image -type f | head -1)"
[ -n "$IMAGE" ] || { echo "no Image"; exit 1; }
cp -f "$IMAGE" "$OUT/Image"

log "6/7 AnyKernel3 打包"
[ -d "$WORK/ak3" ] || git clone --depth 1 "$AK3_REPO" "$WORK/ak3"
rm -rf "$OUT/ak3pack" && mkdir -p "$OUT/ak3pack"
cp -a "$WORK/ak3/." "$OUT/ak3pack/"
rm -rf "$OUT/ak3pack/.git"
cp -f "$OUT/Image" "$OUT/ak3pack/Image"
python3 - "$OUT/ak3pack/anykernel.sh" <<'PY'
import re,sys
p=sys.argv[1]; s=open(p).read()
s=re.sub(r'kernel\.string=.*', 'kernel.string=SukiSU-Nova 5.15.227 for Xiaomi SM8550 (AOSP / Custom ROM Only)', s, count=1)
open(p,'w').write(s)
PY
( cd "$OUT/ak3pack" && zip -qr "../AnyKernel3-sm8550-5.15.227.zip" . )

log "7/7 metadata"
{
  echo "build_time=$(date -u +%FT%TZ)"
  echo "kernel_release=$(strings "$OUT/Image" | grep -m1 'Linux version' || true)"
  echo "sukisu_branch=$KSU_BRANCH"
  echo "suki_version=$SUKI_VERSION"
  echo "ksu_pkg=$KSU_PKG"
  echo "with_susfs=$WITH_SUSFS"
  echo "source=$SRC_REPO@$SRC_BRANCH"
} > "$OUT/BUILD_INFO.txt"
sha256sum "$OUT/Image" "$OUT/AnyKernel3-sm8550-5.15.227.zip" > "$OUT/SHA256SUMS" 2>/dev/null || true
echo DONE; ls -lh "$OUT"
