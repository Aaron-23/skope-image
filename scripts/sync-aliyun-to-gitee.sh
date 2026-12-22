#!/usr/bin/env bash
# =============================================================================
# sync-aliyun-to-gitee.sh — 从阿里云镜像仓库批量同步到 docker-hub.gitee.work
#
# 与 GitHub Actions 流水线（skopeo-copy.yml）同等语义：
#   skopeo copy --all 直拷（保留全架构与 digest）
#   + 源/目标 manifest digest 比对去重（-F 强制重推）
#   + 目标拒收 OCI attestation 时自动改用逐平台 digest 直拷 + 本地组 manifest list（丢弃 attestations）
# 适用场景：gitee 的 Actions secrets 不可用 / 一次性大批量 / 需要本机直接操作
#
# 依赖：docker（skopeo 在固定版本容器内执行，无需本地安装 skopeo）、jq、buildx
#
# 用法：
#   export ALIYUN_CREDS='<阿里云用户名>:<密码>'
#   export GITEE_CREDS='<gitee 用户名>:<密码>'
#   export GITEE_NS='gitee-temporary/monitor'            # 目标命名空间（必填）
#   ./sync-aliyun-to-gitee.sh -f images.txt              # 从文件读取镜像清单
#   ./sync-aliyun-to-gitee.sh repo:tag repo2:tag         # 或直接传参
#   ./sync-aliyun-to-gitee.sh -f images.txt --dry-run    # 只打印 源→目标 映射
#   ./sync-aliyun-to-gitee.sh -f images.txt -F           # 强制重推（忽略 digest 跳过）
#
# 镜像清单每行一条（行尾 # 注释、空行自动忽略）：
#   repo:tag                 -> 目标路径同名同 tag（跨 namespace 同步）
#   repo:tag|目标路径:tag     -> 自定义目标路径（不含 registry/namespace）
#
# 环境变量：
#   ALIYUN_CREDS    源仓库凭证（必填，user:pwd）
#   GITEE_CREDS     目标仓库凭证（必填，user:pwd）
#   ALIYUN_NS       源命名空间（默认 gitosc）
#   GITEE_NS        目标命名空间（必填）
#   SKOPEO_IMAGE    skopeo 容器镜像（默认 quay.io/skopeo/stable:v1.25.1）
#   PARALLEL_COPIES 单镜像内 blob 并行数（默认 6）
#
# 注意：凭证以 user:pwd 形式经 --creds/--password 传入 docker 命令行，
#       本机 ps 可见；请只在受信任的本机使用，勿在共享机器/CI 上跑。
# =============================================================================
set -euo pipefail

ALIYUN_REGISTRY=registry.cn-beijing.aliyuncs.com
GITEE_REGISTRY=docker-hub.gitee.work
ALIYUN_NS="${ALIYUN_NS:-gitosc}"
SKOPEO_IMAGE="${SKOPEO_IMAGE:-quay.io/skopeo/stable:v1.25.1}"
PARALLEL_COPIES="${PARALLEL_COPIES:-6}"
FORCE=0
DRY_RUN=0
LIST_FILE=""
FAILED_FILE="sync-failed-$(date '+%Y%m%d-%H%M%S').txt"

IMAGES=()       # 命令行传入的镜像行
PAIRS=()        # 解析后的 "src|dst" 全路径对

usage() {
  sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
}

# --- sha256 摘要（Linux sha256sum / macOS shasum 兼容） -----------------------
if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum | cut -d' ' -f1; }
else
  sha256() { shasum -a 256 | cut -d' ' -f1; }
fi

# --- 参数解析 -----------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--file)   LIST_FILE="${2:?-f 需要文件路径}"; shift 2 ;;
    -F|--force)  FORCE=1; shift ;;
    --dry-run)   DRY_RUN=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    -*)          echo "未知选项: $1" >&2; usage; exit 2 ;;
    *)           IMAGES+=("$1"); shift ;;
  esac
done

# --- 前置校验 -----------------------------------------------------------------
[ -n "${ALIYUN_CREDS:-}" ] || { echo "缺少环境变量 ALIYUN_CREDS（user:pwd）" >&2; exit 2; }
[ -n "${GITEE_CREDS:-}" ]  || { echo "缺少环境变量 GITEE_CREDS（user:pwd）" >&2; exit 2; }
[ -n "${GITEE_NS:-}" ]     || { echo "缺少环境变量 GITEE_NS（目标命名空间，如 gitee-temporary/monitor）" >&2; exit 2; }
command -v docker >/dev/null 2>&1 || { echo "需要 docker，请先安装并启动 Docker Desktop" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "需要 jq（brew install jq），attestation 兜底场景用它解析 index" >&2; exit 2; }
if [ -n "$LIST_FILE" ] && [ ! -f "$LIST_FILE" ]; then
  echo "清单文件不存在: $LIST_FILE" >&2; exit 2
fi

# --- 解析镜像行 -> PAIRS ------------------------------------------------------
# 行格式：repo:tag 或 repo:tag|目标路径；# 注释与空行忽略
parse_line() {
  local line="${1%%#*}"
  line="$(echo "$line" | xargs)"
  [ -z "$line" ] && return 1
  local repo="${line%%|*}"
  local target="${line#*|}"
  [ "$target" = "$line" ] && target=""
  if printf '%s' "$repo$target" | grep -q '[[:space:]$`]'; then
    echo "非法字符（空白/$/反引号）: $line" >&2
    exit 1
  fi
  if [ -z "$target" ]; then
    target="$repo"
  elif printf '%s' "$target" | grep -q '://'; then
    echo "目标路径不应包含 registry 前缀: $target" >&2
    exit 1
  fi
  PAIRS+=("$ALIYUN_REGISTRY/$ALIYUN_NS/$repo|$GITEE_REGISTRY/$GITEE_NS/$target|$line")
  return 0
}

while IFS= read -r raw || [ -n "$raw" ]; do
  parse_line "$raw" || true
done < "${LIST_FILE:-/dev/null}"
if [ "${#IMAGES[@]}" -gt 0 ]; then
  for img in "${IMAGES[@]}"; do
    parse_line "$img" || true
  done
fi

[ "${#PAIRS[@]}" -gt 0 ] || { echo "没有可同步的镜像（清单为空或全被注释）" >&2; exit 1; }

echo "源仓库: $ALIYUN_REGISTRY/$ALIYUN_NS"
echo "目标仓库: $GITEE_REGISTRY/$GITEE_NS"
echo "镜像数: ${#PAIRS[@]}  force=$FORCE"
echo

if [ "$DRY_RUN" = 1 ]; then
  for p in "${PAIRS[@]}"; do
    echo "  ${p%%|*}  ->  $(echo "$p" | cut -d'|' -f2)"
  done
  exit 0
fi

# --- 环境准备：拉 skopeo 镜像 + 双端登录验证（认证问题尽早暴露） --------------
docker pull "$SKOPEO_IMAGE" >/dev/null
docker run --rm "$SKOPEO_IMAGE" login "$ALIYUN_REGISTRY" \
  --username "${ALIYUN_CREDS%%:*}" --password "${ALIYUN_CREDS#*:}" >/dev/null
docker run --rm "$SKOPEO_IMAGE" login "$GITEE_REGISTRY" \
  --username "${GITEE_CREDS%%:*}" --password "${GITEE_CREDS#*:}" >/dev/null
echo "双端登录验证通过"
echo

# --- 逐条同步 -----------------------------------------------------------------
ok=0; skip=0; fail=0
rerun=''
for p in "${PAIRS[@]}"; do
  src="${p%%|*}"
  dst="$(echo "$p" | cut -d'|' -f2)"
  orig="$(echo "$p" | cut -d'|' -f3)"
  echo "▶ $src  ->  $dst"

  # 1) digest 比对，已同步则跳过
  #    注意：必须先判 docker 退出码再对输出取摘要——inspect 失败时 stdout 为空串，
  #    对空串 sha256 会得到固定值 e3b0c44...，若直接比对会误判两端"一致"而假跳过
  if [ "$FORCE" != 1 ]; then
    if src_raw=$(docker run --rm "$SKOPEO_IMAGE" inspect --raw --creds "$ALIYUN_CREDS" \
                  "docker://$src" 2>/dev/null); then
      src_sum=$(printf '%s' "$src_raw" | sha256)
    else
      src_sum=""
    fi
    if [ -z "$src_sum" ]; then
      echo "  ⚠️ 无法读取源镜像，按未同步处理（拷贝阶段会再报错）"
    else
      if dst_raw=$(docker run --rm "$SKOPEO_IMAGE" inspect --raw --creds "$GITEE_CREDS" \
                    "docker://$dst" 2>/dev/null); then
        dst_sum=$(printf '%s' "$dst_raw" | sha256)
      else
        dst_sum=""
      fi
      if [ -n "$dst_sum" ] && [ "$src_sum" = "$dst_sum" ]; then
        echo "  ⏭️ 已同步（sha256:${src_sum}），跳过"
        skip=$((skip+1)); continue
      fi
    fi
  fi

  # 2) skopeo copy --all；目标拒收 OCI attestation 时逐平台 digest 重组兜底
  start=$SECONDS
  log="$(mktemp -t skopeo-sync)"
  if docker run --rm "$SKOPEO_IMAGE" copy --all --retry-times 3 \
       --src-creds "$ALIYUN_CREDS" --dest-creds "$GITEE_CREDS" \
       --image-parallel-copies "$PARALLEL_COPIES" \
       "docker://$src" "docker://$dst" 2>&1 | tee "$log"; then
    dur=$((SECONDS-start))
    echo "  ✅ 完成（${dur}s）"
    ok=$((ok+1))
  elif grep -q 'unknown manifest class' "$log"; then
    echo "  ⚠️ 目标拒收 OCI attestation，改用逐平台 digest 直拷 + 本地组 manifest list（丢弃 attestations，平台与内容不变）"
    # 不能 --format v2s2（skopeo 转换 attestation 报错），也不能 buildx imagetools 按源
    # digest 引用（会连带复制 subject 关联的 attestation，目标仓库同样拒收）
    platforms=()
    while IFS= read -r line; do
      [ -n "$line" ] && platforms+=("$line")
    done < <(docker run --rm "$SKOPEO_IMAGE" inspect --raw --creds "$ALIYUN_CREDS" "docker://$src" | \
      jq -r '.manifests[] | select(.platform != null and .platform.architecture != "unknown") | "\(.platform.architecture)@\(.digest)"')
    if [ "${#platforms[@]}" -eq 0 ]; then
      echo "  ❌ 源镜像 index 中无可用平台 manifest"
      fail=$((fail+1)); rerun="${rerun}${orig}"$'\n'
    else
      case "$src" in
        *@*) src_repo="${src%%@*}" ;;
        *)   src_repo="${src%:*}" ;;
      esac
      tmp_refs=()
      for p in "${platforms[@]}"; do
        arch="${p%%@*}"
        d="${p#*@}"
        echo "    拷贝平台 $arch ($d) -> 临时 tag"
        docker run --rm "$SKOPEO_IMAGE" copy --retry-times 3 \
          --src-creds "$ALIYUN_CREDS" --dest-creds "$GITEE_CREDS" \
          --image-parallel-copies "$PARALLEL_COPIES" \
          "docker://$src_repo@$d" "docker://$dst.synctmp-$arch"
        tmp_refs+=("$dst.synctmp-$arch")
      done
      docker login "$GITEE_REGISTRY" --username "${GITEE_CREDS%%:*}" --password "${GITEE_CREDS#*:}" >/dev/null
      if docker manifest create "$dst" "${tmp_refs[@]}" && docker manifest push "$dst"; then
        dur=$((SECONDS-start))
        echo "  ✅ 完成（逐平台重组，${dur}s）"
        ok=$((ok+1))
      else
        echo "  ❌ manifest list 组包/推送失败（详见上方日志）"
        fail=$((fail+1)); rerun="${rerun}${orig}"$'\n'
      fi
      for t in "${tmp_refs[@]}"; do
        docker run --rm "$SKOPEO_IMAGE" delete --creds "$GITEE_CREDS" "docker://$t" \
          || echo "  ⚠️ 临时 tag 清理失败（可手动删除）: $t"
      done
    fi
  else
    echo "  ❌ 失败（详见上方日志）"
    fail=$((fail+1)); rerun="${rerun}${orig}"$'\n'
  fi
  rm -f "$log"
done

# --- 汇总 ---------------------------------------------------------------------
echo
echo "===== 同步结果: ${ok}/${#PAIRS[@]} 成功（跳过 ${skip}，失败 ${fail}） ====="
if [ "$fail" -gt 0 ]; then
  printf '%s' "$rerun" > "$FAILED_FILE"
  echo "失败清单已写入: ${FAILED_FILE}（可直接改作下次输入）"
  echo "$rerun" | sed '/^$/d' | sed 's/^/  失败: /'
  exit 1
fi
