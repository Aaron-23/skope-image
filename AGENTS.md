# AGENTS.md

> 面向 AI 编码助手 / 自动化 agent 的项目说明。改动本仓库前请先读完本文件。

## 项目是什么

`skope-image` 是一个**纯 GitHub Actions 的镜像转推 / 多架构构建仓库**，无应用代码、无构建产物。
核心资产是 `.github/workflows/` 下的三个 workflow 和 `records/` 下的转推记录。

- `skopeo-copy.yml` — **主流水线**（Skopeo copy images）：`skopeo copy --all` 批量直拷，保留全架构与 digest
- `docker-image.yml` / `build-images.yml` — 历史单镜像 FROM 重建（阿里云 / docker-hub.gitee.work），仅在需要重建镜像时使用（运行时生成 Dockerfile，仓库不追踪）
- `scripts/sync-aliyun-to-gitee.sh` — 本地批量同步脚本（阿里云 → docker-hub.gitee.work），workflow 之外的补充通道；与 skopeo-copy.yml 同等语义（digest 去重 / attestation 逐平台重组兜底 / 失败清单）

## 主流水线架构（skopeo-copy.yml）

```
prepare ── 解析 inputs.images（每行 `源` 或 `源|目标路径`）→ JSON matrix（含 idx/src/dst/orig）
  │
  ▼
copy ── matrix 并行，每镜像一个 runner（fail-fast: false）：
  │   Validate credentials → Check synced(digest 比对) → skopeo copy(--all) → Inspect →
  │   Write result-<idx>.json → upload artifact
  │   （copy step 用 continue-on-error:true 保证失败也照常写 result/artifact；
  │     末尾 Mark job status 统一 exit 1 把 job 标红，失败不在 copy step 提前中断）
  ▼
record ── 汇总 result-*.json → records/<ts>-run<N>.md + 更新 records/index.md → git push
```

关键设计：

- skopeo 在**固定版本容器**（env `SKOPEO_IMAGE`，当前 `quay.io/skopeo/stable:v1.25.1`）中执行，认证用 `--dest-creds "$DEST_CREDS"`（secrets 拼成 `user:pwd`，GitHub 会逐个掩码）
- 已同步镜像记 `⏭️ skipped` 跳过：多架构按**平台 manifest digest 集合**比对（兼容 attestation 重组兜底）、单架构按整体 manifest 字节比对，且集合匹配后逐个校验子 manifest 可达（防 list 悬空误判）；`force=true` 输入可强制重推
- 目标仓库拒收 OCI attestation 时（日志含 `unknown manifest class`）自动改用**逐平台 digest 直拷 + 本地组 manifest list** 重试：按平台筛出真实 manifest 逐个 skopeo 直拷到目标临时 tag（`*.synctmp-<arch>`，**必须保留**——子 manifest 靠 tag 保活），再 `docker manifest create/push` 组 list（attestation 的平台是 `unknown/unknown`，按平台筛选天然排除）
- 失败镜像输出**可直接粘贴回 images 输入的重跑列表**（step summary + `rerun-images` artifact + 记录文件）
- record job 用 `concurrency` 组串行化，push 前 `pull --rebase -X theirs` 最多重试 3 次
- record job 带 `if: always()`：即使 copy 全部失败也会汇总落记录；超时 prepare 5min / copy 60min / record 10min
- artifact 保留策略：`result-*` 7 天、`rerun-images` 30 天
- 版本与并行参数集中在 workflow 顶部 env：`SKOPEO_IMAGE`（固定 skopeo 版本，升级只改这一处）、`PARALLEL_COPIES`（单镜像内 blob 并行数）、`TZ`（记录时间为 Asia/Shanghai）
- status 判定契约：`synced=true → skipped`；`copy outcome=success → success`；其余 `failed`。`duration` 仅 success 有意义，skipped/failed 恒为 0

## 改动时的硬性规则

1. **bash 变量后接全角/多字节字符必须写 `${var}` 花括号形式**
   如 `"**结果: ${ok}/${total} 成功（跳过 ${skip}）**"`。写 `$skip，` 会在 bash 3.2（macOS 默认）触发多字节解析 bug（`skip: unbound variable`）。CI 上是 bash 5.x 不会炸，但本地验证会误导。
2. **改完 workflow 必须做三项验证**（都在本地可跑）：
   - `python3 -c "import yaml; yaml.safe_load(open(f))"` 解析每个 yml
   - 用 PyYAML 取出每个 `run:` 块逐个 `bash -n`
   - 解析/汇总类逻辑用样例数据实跑一遍（prepare 的矩阵、record 的汇总都曾被这样验证）
3. **result JSON 结构是 prepare/copy/record 之间的契约**，字段：`idx/src/dst/orig/status/archs/duration`。
   `status ∈ {success, skipped, failed}`。改字段必须三处同步改。
4. **record 的 commit message 必须带 `[skip ci]`**，否则记录提交会触发新一轮 workflow。
5. **不要往 `records/` 手工加文件**，它由 record job 生成并维护索引。
6. Secrets 分两套，新增目标仓库时在 workflow 头部注释、prepare 的 `case "$TARGET"`、copy job 的 env（`REGISTRY`/`REG_USER`/`REG_PWD`/`DEST_CREDS`）、README Secrets 清单 四处同步：
   - aliyun → `DOCKER_REGISTRY` / `DOCKER_HUB_USERNAME` / `DOCKER_HUB_PWD`
   - gitee → `DOCKER_REGISTRY_OSC` / `DOCKER_HUB_USERNAME_OSC` / `DOCKER_HUB_PWD_OSC`

## inputs.images 格式

```
源镜像                       -> 目标名取源路径最后一段，tag 不变
源镜像|目标路径(:tag)         -> 自定义目标路径（不含 registry/namespace）
源镜像@sha256:...|目标:tag    -> digest 引用必须显式写目标路径（解析阶段强制校验）
```

行尾 `#` 注释与空行忽略；含空白/`$`/反引号/`://` 的行在 prepare 阶段直接报错。

## 已知限制 / 坑

- 目标仓库拒收 OCI attestation（skopeo 日志含 `unknown manifest class`）时自动按平台 digest 重组兜底；推过的 manifest list 顶层字节与源不同，但平台 digest 集合一致，**重跑会被正确跳过**（不会反复重拷）。兜底不能走 `--format v2s2`（skopeo 转换 attestation 报 `unsupported image-specific operation on artifact`），也不能让 buildx imagetools 按源 digest 直引（会连带复制 `subject` 关联的 attestation，阿里云拒收）——必须逐平台拷到临时 tag 后用 `docker manifest` 组 list
- `docker-hub.gitee.work`（gitee 目标）曾因 secrets 问题整批 0 秒失败（见 `records/20261222-103629-run5.md`）；现在的 Validate 步骤会直接报出原因
- `skopeo delete` 删 tag 删的是 **manifest 本体**而非仅解绑 tag：兜底路径留下的 `*.synctmp-<arch>` 临时 tag 若被删除，子 manifest 会一并消失，manifest list 的 digest 引用悬空，`docker pull` 报 `manifest unknown`。这些临时 tag 是保活子 manifest 的引用，**不能清理**（真要清理得用云厂商自己的 untag API，如阿里云 CR 的 DeleteTag）
- skopeo **不支持 `repo:tag@digest` 混合引用**（`Docker references with both a tag and digest are currently not supported`）：按 digest 引用子 manifest 前必须先去掉 tag（`repo@digest` 才合法），否则 inspect 解析失败被误判为"子 manifest 缺失"导致重拷
- GitHub matrix 上限 256 个 job；`images` 行数勿超此数

## 提交 / 发布

- master 即生产：合并即生效，无额外发布步骤
- 分支命名 `optimize/xxx`、`fix/xxx`；commit message 用中文简述（`perf:` / `fix:` / `docs:` 前缀）
- README 顶部的三个状态徽章对应三个 workflow 文件名，重命名 workflow 文件时同步更新 badge URL
- 功能分支合并后即删除（如 `optimize/skopeo-copy` 已并入 master，属陈旧分支）；不要提交 `.DS_Store` 等系统文件——仓库根目录已有一个误入的 `.DS_Store`，应 `git rm --cached` 并补 `.gitignore`

## 背景文档

仓库外的需求分析见 `skope-image-转推优化分析.md`（不在本仓库内）；运行历史与失败案例直接看 `records/`。
