# 精简镜像与分层拉取（NAS 友好版）

## 背景

官方 `ghcr.io/rachelos/we-mp-rss:latest` 约 **2GB**（压缩后），且包含 webkit、Xvfb/X11
全家桶和编译工具链。在**家用网络直连 ghcr.io** 时基本拉不动：

- 国内访问 GHCR 的国际链路**连接寿命只有几十分钟**，且中断后**已下载的层内进度全部丢弃**（层是原子单位）
- 实测完整版镜像 10+ 次拉取全部失败，死亡点集中在 1.4–1.6GB 的巨型层重传循环
- Docker Hub 国内加速镜像（1ms.run / daocloud 等）只代理 docker.io，**不代理 ghcr.io 路径**
- NAS 的 Docker 套件普遍没有 `docker load`/`save` 开放接口，"PC 下载后导入"走不通

## 解法：两条腿

### 1. 砍体积（Dockerfile.slim）

- 只装 chromium（`BROWSER_TYPE=chromium` + `HEADLESS=true`，跳过 webkit 与 Xvfb）
- runtime 基础镜像从 base-full 换成 `ubuntu:22.04` + chromium 运行库 + 中文字体
- 多阶段构建：builder 跑 `install.sh`，runtime 只 COPY 产物
- venv 剥离 `__pycache__`、`*.pyc`、pip 自身与 share 文档（约省 30%+）
- **代价**：PDF 导出不可用（上游本来也没装 LibreOffice）；RSS / md / docx 导出、
  Webhook、文章抓取全部不受影响

> 注意 venv 路径：`install.sh` 把虚拟环境放在 `${PLANT_PATH}_$(uname -m)`（即
> `/app/env_x86_64`），不是 `$PLANT_PATH` 本身。runtime 里用
> `ln -s /opt/venv-real "/app/env_$(uname -m)"` 接回。Playwright 浏览器路径被
> `install.sh` 生成的 `environment.sh` 固化为 `/opt/pw-browsers`，运行期改环境变量无效，
> 浏览器必须放在那里。

### 2. 拆大层（断点续传的关键）

Docker 层是拉取的**最小原子单位**——300MB 的层断在 299MB 处也要整个重来，
但已**完成**的层会被 daemon 缓存、重试时秒过。所以把镜像切成小层：

| 层 | 大小（压缩） | 内容 |
|---|---|---|
| ubuntu 基础 | 30MB | 与其他镜像共享，通常已有缓存 |
| apt 运行库 | 90MB | chromium 依赖 + noto CJK 字体 |
| python | 113MB | `/usr/local`（COPY --from=builder） |
| venv | 246MB | 剥离后的 Python 依赖 |
| 浏览器 | 300MB | `/opt/pw-browsers` |

全部合计 **783MB**，单层最大 300MB——每层都在一次典型连接寿命内能拉完。

构建期做到每层独立：`COPY --from=builder /usr/local`、`/opt/venv`、`/opt/pw-browsers`
分开 COPY（合一个 RUN/COPY 就会合成一整层，前功尽弃）。

## 发布与部署

- CI（`.github/workflows/docker-hardened.yml` 的 `build-and-push-slim` job）在每次
  push main 时自动构建并发布：
  - tag：`ghcr.io/freedombin/we-mp-rss:hardened-slim`
  - 另附 `slim-sha-<git sha>` 便于溯源
- **部署务必用 digest pin**（tag 会漂移，digest 不可变）：

```yaml
image: ghcr.io/freedombin/we-mp-rss@sha256:190f99e26f4143bb7b3565f471ad1c5beac66d12ed6b7a210a853e2d87b60cf6
```

当前 digest 对应的层清单可用下面命令核对（无需登录）：

```bash
curl -s "https://ghcr.io/token?scope=repository:freedombin/we-mp-rss:pull" | jq -r .token
# → 用 token 请求 /v2/freedombin/we-mp-rss/manifests/<digest> 即可看到 layers
```

- NAS compose 示例：`compose/docker-compose-nas.yaml`（digest pin + 仅内网绑定 +
  cap_drop + tmpfs noexec）。部署：

```bash
export WEBAPI_PASSWORD='改成强密码'
export NAS_LAN_IP=192.168.31.x          # NAS 内网 IP；留空则绑 127.0.0.1
docker compose -f compose/docker-compose-nas.yaml up -d
```

- 拉取失败的自动重试：写个轮询循环（查 `docker images` 里该镜像状态，FAILED 就重新
  fire pull，COMPLETED 就 compose up），示例见 `examples/nas/deploy-loop.ps1`
  （PowerShell，适配绿联 UGOS 的 unc CLI，思路可移植到任何弱网环境）

## 效果

- 2GB → **783MB**（-61%），最大层 575MB → **300MB**
- 实测弱网（~16KB/s 峰值、连接经常断）下，靠"层缓存 + 自动重拉"能在一两天内
  完成原本永远无法完成的拉取
- 镜像与完整版同源同审计（同一个 security-hardening 分支、同一套 AST 沙箱加固）
