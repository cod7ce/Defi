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
  echo "✓ 检查模式完成（未改动运行中的 Defi）。需要安装请运行：./script/dev.sh install"
  exit 0
fi

echo "==> [4/4] 编译签名并安装到 ~/Applications/Defi.app..."
./script/dev.sh install 2>&1 | cat
/Users/dingnAn/Applications/Defi.app/Contents/MacOS/defi wait-idle 15 >/dev/null 2>&1 || true
/Users/dingnAn/Applications/Defi.app/Contents/MacOS/defi doctor
echo "✓ 同步并安装完成（当前基线：$TARGET_REF ${TARGET_SHA:0:7}）。"
