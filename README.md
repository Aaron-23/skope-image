# skope-image

基于 GitHub Actions 的镜像转推 / 多架构构建仓库。

## Skopeo copy images（推荐：多镜像批量转推）

Actions → **Skopeo copy images (Multi architecture)** → Run workflow：

| 参数 | 说明 |
|---|---|
| `target` | 目标仓库：`aliyun`（registry.cn-beijing.aliyuncs.com）或 `gitee`（docker-hub.gitee.work） |
| `namespace` | 目标命名空间，如 `gitosc` / `gitee-test` |
| `images` | 镜像列表，每行一个 |

`images` 每行两种格式：

```
# 1) 只写源镜像：目标仓库名取源路径最后一段，tag 不变
quay.io/victoriametrics/vmagent:v1.158.0
#    -> <registry>/<namespace>/vmagent:v1.158.0

# 2) 源镜像|目标路径：自定义目标路径（不含 registry/namespace）
quay.io/victoriametrics/operator:v0.76.0|victoriametrics/operator:v0.76.0
```

特性：

- `skopeo copy --all` 直拷，保留源镜像**全部架构与 digest**（不是 FROM 重建）
- 每个镜像一个并行 matrix job，单个失败不影响其他（`fail-fast: false`）
- 行尾 `#` 注释与空行自动忽略
- 每次运行自动生成记录文件提交到 `records/` 目录（镜像、过程、结果、耗时），并维护 `records/index.md` 索引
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

[![Build images-ali(Multi architecture)](https://github.com/Aaron-23/skope-image/actions/workflows/docker-image.yml/badge.svg)](https://github.com/Aaron-23/skope-image/actions/workflows/docker-image.yml)
