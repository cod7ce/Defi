#!/usr/bin/env bash
# 一键同步上游 qeude/Defi -> rebase 个人薄补丁 -> 官方单测验证 -> （可选）编译签名安装
# 用法：
#   ./script/sync_personal.sh                # 拉取 upstream/main，rebase 补丁，跑 verify，全绿后安装运行
#   ./script/sync_personal.sh --check-only   # 仅拉取、rebase 并跑 verify，不触碰当前运行中的桌面 Defi
#   ./script/sync_personal.sh --target v0.22.0  # 基于指定上游 tag 重放补丁
#   ./script/sync_personal.sh --no-push      # 不推送 personal 分支到 origin

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

TARGET_REF="upstream/main"
CHECK_ONLY=0
PUSH_ORIGIN=1
FORCE_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check-only) CHECK_ONLY=1; shift ;;
    --no-push) PUSH_ORIGIN=0; shift ;;
    --force) FORCE_RUN=1; shift ;;
    --target) TARGET_REF="${2:?--target requires a git ref}"; shift 2 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      exit 2
      ;;
  esac
done

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [[ "$CURRENT_BRANCH" != "personal" ]]; then
  echo "请先切到 personal 分支（当前为 $CURRENT_BRANCH）。" >&2
  exit 1
fi

if [[ -n "$(git status --porcelain)" ]]; then
  echo "工作区存在未提交改动，请先提交或暂存后再同步。" >&2
  exit 1
fi

BACKUP_SHA="$(git rev-parse HEAD)"
echo "==> [1/4] 拉取上游仓库 (upstream)..."
git fetch upstream --tags

TARGET_SHA="$(git rev-parse "$TARGET_REF")"
MERGE_BASE="$(git merge-base HEAD "$TARGET_SHA")"

if [[ "$MERGE_BASE" == "$TARGET_SHA" && "$FORCE_RUN" -eq 0 ]]; then
  echo "personal 分支已包含 $TARGET_REF（${TARGET_SHA:0:7}），无需 rebase。"
else
  echo "==> [2/4] 将 personal 补丁重放到 $TARGET_REF (${TARGET_SHA:0:7})..."
  if ! git rebase "$TARGET_REF"; then
    echo "!! Rebase 发生冲突，已自动中止并恢复到原状态 (${BACKUP_SHA:0:7})。" >&2
    git rebase --abort || true
    exit 1
  fi
fi

echo "==> [3/4] 运行官方无桌面校验 (script/dev.sh verify)..."
if ! ./script/dev.sh verify; then
  echo "!! verify 未通过，自动回滚 personal 到原提交 (${BACKUP_SHA:0:7})。" >&2
  git reset --hard "$BACKUP_SHA"
  exit 1
fi

if [[ "$PUSH_ORIGIN" -eq 1 ]]; then
  echo "==> 同步推送 personal 分支到 origin..."
  git push --force-with-lease origin personal
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  echo "✓ 检查模式完成（未改动运行中的 Defi）。需要安装到 /Applications/Defi.app 请运行：./script/sync_personal.sh --force --no-push"
  exit 0
fi

INSTALL_ROOT="${DEFI_INSTALL_ROOT:-/Applications}"
INSTALL_BUNDLE="$INSTALL_ROOT/Defi.app"
INSTALLED_CLI="$INSTALL_BUNDLE/Contents/MacOS/defi"
STAGING_BUNDLE="$REPO_ROOT/dist/Defi.app"
PROCESS_NAME="defi-daemon"
BUNDLE_ID="com.qeude.defi"

# 若已安装版本存在且未显式指定签名证书，沿用其证书以保持 TCC 权限连续
if [[ -z "${DEFI_CODESIGN_IDENTITY:-}" && -d "$INSTALL_BUNDLE" ]]; then
  CERT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/defi-installed-cert.XXXXXX")"
  if codesign -d --extract-certificates="$CERT_DIR/cert-" "$INSTALL_BUNDLE" >/dev/null 2>&1 \
    && [[ -f "$CERT_DIR/cert-0" ]]; then
    DEFI_CODESIGN_IDENTITY="$(openssl x509 -inform DER -in "$CERT_DIR/cert-0" -noout -fingerprint -sha1 \
      | awk -F= '{ gsub(":", "", $2); print toupper($2) }')"
    export DEFI_CODESIGN_IDENTITY
  fi
  rm -rf "$CERT_DIR"
fi

echo "==> [4/4] 编译签名并安装到 $INSTALL_BUNDLE..."
./script/build_and_run.sh --stage 2>&1 | cat

codesign --verify --deep --strict "$STAGING_BUNDLE"
[[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$STAGING_BUNDLE/Contents/Info.plist")" == "$BUNDLE_ID" ]] \
  || { echo "Unexpected staged bundle identifier" >&2; exit 1; }
if [[ -d "$INSTALL_BUNDLE" ]]; then
  "$REPO_ROOT/script/check_signing.sh" "$INSTALL_BUNDLE" "$STAGING_BUNDLE"
fi

mkdir -p "$INSTALL_ROOT"
INSTALL_TX="$(mktemp -d "$INSTALL_ROOT/.Defi-install.XXXXXX")"
PREV_BUNDLE="$INSTALL_TX/previous/Defi.app"
CAND_BUNDLE="$INSTALL_TX/candidate/Defi.app"
mkdir "$INSTALL_TX/previous" "$INSTALL_TX/candidate"
COMMITTED=0
REPLACED=0
WAS_RUNNING=0
pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1 && WAS_RUNNING=1

cleanup_install() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ "$COMMITTED" -eq 0 ]] && { [[ "$REPLACED" -eq 1 ]] || [[ -d "$PREV_BUNDLE" ]]; }; then
    echo "!! 安装失败，正在恢复原有 $INSTALL_BUNDLE..." >&2
    "$INSTALLED_CLI" service stop >/dev/null 2>&1 || true
    for _ in {1..100}; do
      pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1 || break
      sleep 0.1
    done
    if ! pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1; then
      rm -rf "$INSTALL_BUNDLE"
      [[ -d "$PREV_BUNDLE" ]] && mv "$PREV_BUNDLE" "$INSTALL_BUNDLE"
      [[ "$WAS_RUNNING" -eq 1 && -x "$INSTALLED_CLI" ]] && "$INSTALLED_CLI" service start >/dev/null 2>&1 || true
    else
      echo "!! defi-daemon 仍在运行，备份保留在 $INSTALL_TX" >&2
      exit 1
    fi
  fi
  rm -rf "$INSTALL_TX"
  exit "$rc"
}
trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ditto "$STAGING_BUNDLE" "$CAND_BUNDLE"
codesign --verify --deep --strict "$CAND_BUNDLE"

LAUNCH_AT_LOGIN=0
if [[ -x "$INSTALLED_CLI" ]]; then
  "$INSTALLED_CLI" service status 2>/dev/null | grep -q 'launch-at-login=enabled' && LAUNCH_AT_LOGIN=1
  "$INSTALLED_CLI" service stop >/dev/null 2>&1 || true
  "$INSTALLED_CLI" quit >/dev/null 2>&1 || true
elif command -v defi >/dev/null 2>&1; then
  defi service stop >/dev/null 2>&1 || true
  defi quit >/dev/null 2>&1 || true
fi
for _ in {1..50}; do
  pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1 || break
  sleep 0.1
done
if pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1; then
  pkill -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1 || true
  for _ in {1..50}; do
    pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1 || break
    sleep 0.1
  done
fi
if pgrep -u "$(id -u)" -x "$PROCESS_NAME" >/dev/null 2>&1; then
  echo "!! $PROCESS_NAME 无法停止，中止安装。" >&2
  exit 1
fi

[[ -d "$INSTALL_BUNDLE" ]] && mv "$INSTALL_BUNDLE" "$PREV_BUNDLE"
REPLACED=1
mv "$CAND_BUNDLE" "$INSTALL_BUNDLE"
codesign --verify --deep --strict "$INSTALL_BUNDLE"

if [[ -w /opt/homebrew/bin ]]; then
  ln -sfn "$INSTALLED_CLI" /opt/homebrew/bin/defi
fi

[[ "$LAUNCH_AT_LOGIN" -eq 1 ]] && "$INSTALLED_CLI" service enable >/dev/null 2>&1 || true
"$INSTALLED_CLI" service start
for _ in {1..100}; do
  if "$INSTALLED_CLI" status >/dev/null 2>&1 \
    && [[ "$(pgrep -u "$(id -u)" -x "$PROCESS_NAME" | wc -l | tr -d ' ')" -eq 1 ]]; then
    COMMITTED=1
    break
  fi
  sleep 0.1
done
if [[ "$COMMITTED" -ne 1 ]]; then
  echo "!! Defi 启动超时，将回滚。" >&2
  exit 1
fi

"$INSTALLED_CLI" wait-idle 15 >/dev/null 2>&1 || true
"$INSTALLED_CLI" doctor
echo "✓ 同步并安装完成（路径：$INSTALL_BUNDLE，基线：$TARGET_REF ${TARGET_SHA:0:7}）。"
