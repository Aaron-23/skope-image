# skope-image

基于 GitHub Actions 的镜像转推 / 多架构构建仓库。

[![Skopeo copy images (Multi architecture)](https://github.com/Aaron-23/skope-image/actions/workflows/skopeo-copy.yml/badge.svg)](https://github.com/Aaron-23/skope-image/actions/workflows/skopeo-copy.yml)
[![Build images-ali(Multi architecture)](https://github.com/Aaron-23/skope-image/actions/workflows/docker-image.yml/badge.svg)](https://github.com/Aaron-23/skope-image/actions/workflows/docker-image.yml)
[![Build images-osc(Multi architecture)](https://github.com/Aaron-23/skope-image/actions/workflows/build-images.yml/badge.svg)](https://github.com/Aaron-23/skope-image/actions/workflows/build-images.yml)

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg?style=flat-square)](https://github.com/Aaron-23/skope-image/blob/master/LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/Aaron-23/skope-image?style=flat-square)](https://github.com/Aaron-23/skope-image/stargazers)
[![GitHub forks](https://img.shields.io/github/forks/Aaron-23/skope-image?style=flat-square)](https://github.com/Aaron-23/skope-image/network/members)
[![GitHub issues](https://img.shields.io/github/issues/Aaron-23/skope-image?style=flat-square)](https://github.com/Aaron-23/skope-image/issues)
[![GitHub last commit](https://img.shields.io/github/last-commit/Aaron-23/skope-image?style=flat-square)](https://github.com/Aaron-23/skope-image/commits/master)
[![GitHub commit activity](https://img.shields.io/github/commit-activity/m/Aaron-23/skope-image?style=flat-square)](https://github.com/Aaron-23/skope-image/commits/master)

## Skopeo copy images（推荐：多镜像批量转推）

Actions → **Skopeo copy images (Multi architecture)** → Run workflow：

| 参数 | 说明 |
|---|---|
| `target` | 目标仓库：`aliyun`（registry.cn-beijing.aliyuncs.com）或 `gitee`（docker-hub.gitee.work） |
| `namespace` | 目标命名空间，如 `gitosc` / `gitee-test` / `gitee-temporary/monitor` |
| `images` | 镜像列表，每行一个 |
| `force` | 勾选后忽略 digest 比对，强制全部重新转推 |

`images` 每行两种格式：

```
# 1) 只写源镜像：目标仓库名取源路径最后一段，tag 不变
quay.io/victoriametrics/vmagent:v1.158.0
#    -> <registry>/<namespace>/vmagent:v1.158.0

# 2) 源镜像|目标路径：自定义目标路径（不含 registry/namespace）
quay.io/victoriametrics/operator:v0.76.0|victoriametrics/operator:v0.76.0

# 3) digest 引用：必须显式写目标路径（无法从 digest 推导默认 tag）
quay.io/foo/bar@sha256:abc...|bar:v1.0.0
```

特性：

- `skopeo copy --all` 直拷，保留源镜像**全部架构与 digest**（不是 FROM 重建）
- skopeo 固定为 `quay.io/skopeo/stable:v1.25.1` 容器执行（版本可控），blob 并行拷贝
- 拷贝前比对源/目标 manifest digest，**已同步的镜像自动跳过**（记录为 ⏭️ skipped）；`force` 可强制重推
- 拷贝前显式校验目标 secrets 并登录，认证失败立即报出原因（不再 0 秒静默失败）
- 每个镜像一个并行 matrix job，单个失败不影响其他（`fail-fast: false`）
- 失败镜像自动生成**可直接粘贴回 `images` 输入的重跑列表**（step summary + artifact + 记录文件）
- 行尾 `#` 注释与空行自动忽略；非法格式（如 digest 引用未写目标）在解析阶段即报错
- 每次运行自动生成记录文件提交到 `records/` 目录（镜像、过程、结果、耗时），并维护 `records/index.md` 索引；记录提交已串行化，并发运行不丢失
- 认证 Secrets：
  - aliyun → `DOCKER_REGISTRY` / `DOCKER_HUB_USERNAME` / `DOCKER_HUB_PWD`
  - gitee → `DOCKER_REGISTRY_OSC` / `DOCKER_HUB_USERNAME_OSC` / `DOCKER_HUB_PWD_OSC`

完整示例（监控组件一批转推）：

```
grafana/grafana:13.4.0
quay.io/victoriametrics/vmstorage:v1.158.0-cluster
quay.io/victoriametrics/vmselect:v1.158.0-cluster
quay.io/victoriametrics/vminsert:v1.158.0-cluster
quay.io/victoriametrics/vmagent:v1.158.0
quay.io/victoriametrics/vmalert:v1.158.0
quay.io/victoriametrics/operator:v0.76.0|vmoperator:v0.76.0
registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0
registry.k8s.io/node-problem-detector/node-problem-detector:v1.37.0
quay.io/prometheus/node-exporter:v1.13.1
```

## 历史 workflow（单镜像 FROM 重建）

- `docker-image.yml` → 阿里云（Build images-ali）
- `build-images.yml` → docker-hub.gitee.work（Build images-osc）

仅当需要重建镜像（如追加层）时使用；纯转推请用上面的 skopeo 流水线。
