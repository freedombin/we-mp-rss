# we-mp-rss 安全加固版（Hardened Fork）

本仓库是 [rachelos/we-mp-rss](https://github.com/rachelos/we-mp-rss)（上游 commit
`8fe5bf9`，2026-11-22）的安全审计 + 加固 fork。起因是上游 issue
[#485](https://github.com/rachelos/we-mp-rss/issues/485)（2026-10-30）：有用户在容器内
发现挖矿程序（`/tmp/hash`，占约 7 核）与持久化后门（自启脚本、异常 SSH 公钥、尝试向宿主机
Redis 写公钥）。上游维护者关闭了 issue 但未公开根因调查。

## 审计结论（2026-11-30）

**源码里没有内置挖矿/后门代码。** 全仓库检索（挖矿特征串、反向 shell、持久化位置、
混淆载荷、外联域名）全部零命中；`base64` 解码均为文章 ID/图片数据；前端 109 个 JS
仅引用主流域名（微信/钉钉/翻译/CDN）；依赖全为主流固定版本；CI 从源码构建镜像。
`atack.py` 是一个防御性的端口扫描演示脚本，与攻击无关（本 fork 仍将其删除，见下）。

**根因是漏洞被外部利用，不是供应链投毒：** 修复前的 `GET /rss/{feed_id}?ext=<非标准扩展>&template=<payload>`
允许**匿名**传入自定义模板，经 `core/rss.py` 进入 `core/lax/template_parser.py` 的
`eval()/exec()`。防护只有一个子串黑名单，可用
`{{=[c for c in ().__class__.__base__.__subclasses__() if c.__name__=='os'][0]...}}`
一步绕过拿到 os 模块 → 任意命令执行 → 写入 `/tmp/hash` 挖矿并横向移动（宿主 Redis/SSH）。
上游已在 2026-11-03（commit `597de98`）给该端点加了"管理员 + 显式开启"守卫
（`core/security.py` 的 `guard_rss_template` / `require_web_updater`），
但模板引擎本身**仍然可绕**——管理员配置的 webhook/消息模板（甚至未来任何一个新入口）
再次把表达式送进 eval 时，同样的链路仍然通向 RCE。

## 本 fork 的修改

1. **模板表达式 AST 沙箱**（`core/lax/template_parser.py`）
   - 新增 `validate_expression_ast()`：白名单 AST 节点校验，拒绝任何以 `_` 开头的
     属性访问（`__class__`、`__globals__`、`__subclasses__`…）与以 `__` 开头的
     名字（除引擎自身的 `__result__`），拒绝 import/lambda/函数定义等节点。
   - 全部 7 处 `eval()/exec()` 调用点改走 `_safe_eval()/_safe_exec()`；
     旧黑名单保留作纵深防御。
   - eval 环境显式 `'__builtins__': {}`（否则 Python 会自动注入完整 builtins 模块），
     并补充了一批良性内置（`len/str/sorted/map/…`）保证存量模板兼容。
   - 回归测试：`core/lax/test_template_parser.py` 16 项全过
     （含 7 项新安全测试：subclass 链、`__globals__`、`__builtins__`、import 语句必须被拒，
     `len()`/字典方法/普通运算必须照常工作）。
2. **默认密码随机化**（`init_sys.py`）：未设 `PASSWORD` 环境变量时生成 16 位随机密码，
   仅首次创建用户时打印一次。彻底消灭 `admin/admin@123`。
3. **删除 `atack.py`**：端口扫描演示脚本，RSS 服务不需要它。
4. **加固部署模板**（`compose/docker-compose-hardened.yaml`）：
   - 仅内网监听（`${LAN_IP:-127.0.0.1}:8001:8001`）；
   - `no-new-privileges` + `cap_drop: ALL`；
   - `/tmp` 挂 noexec tmpfs（#485 的矿就住在 `/tmp/hash`）；
   - 强制显式传 `WEBAPI_PASSWORD`，日志轮转，健康检查；
   - 注释好的飞书/钉钉 webhook 环境变量块；
   - 默认从本 fork 源码构建镜像（不拉不可验证的上游 `:latest`）。

## 部署（内网 NAS）

```bash
# 方式 A（推荐）：使用 GitHub Actions 自动构建的 GHCR 镜像
#   （.github/workflows/docker-hardened.yml，push 到 main 自动构建）
docker pull ghcr.io/freedombin/we-mp-rss:hardened
LAN_IP=<NAS内网IP> WEBAPI_PASSWORD=<强密码> \
  docker compose -f compose/docker-compose-hardened.yaml up -d
# 国内拉不动 ghcr 时可用镜像加速前缀，例如：
#   docker pull docker.1ms.run/ghcr.io/freedombin/we-mp-rss:hardened
#   docker tag  docker.1ms.run/ghcr.io/freedombin/we-mp-rss:hardened ghcr.io/freedombin/we-mp-rss:hardened

# 方式 B：在 NAS 上从源码构建
LAN_IP=<NAS内网IP> WEBAPI_PASSWORD=<强密码> \
  docker compose -f compose/docker-compose-hardened.yaml up -d --build

# 看随机密码（若没设 WEBAPI_PASSWORD）：
docker logs we-mp-rss 2>&1 | grep -A2 "凭据"
```

飞书/钉钉推送：在 UI 里配置 webhook（或编辑 compose 里注释的环境变量后重启）。
高危开关 `safe.enable_custom_rss_template`、`safe.enable_web_updater` 保持关闭；
现在即使开启，模板表达式也在 AST 沙箱内。

## 入侵自查清单（部署前后各做一次）

容器内（`docker exec -it we-mp-rss sh`）：

```sh
ls -la /tmp /var/tmp /dev/shm          # 可疑二进制（如 hash）
cat /root/.ssh/authorized_keys 2>/dev/null
cat /etc/rc.local 2>/dev/null
crontab -l 2>/dev/null; ls /etc/cron*
ps aux | grep -v grep | grep -Ei 'hash|xmr|kdev|miner|stratum'
top -b -n1 | head -15                  # 异常 CPU
```

宿主机/NAS：

```sh
docker ps -a                           # 未知容器
docker inspect we-mp-rss --format '{{.HostConfig.PortBindings}}'  # 端口是否意外暴露 0.0.0.0
ls -la ~/.ssh/authorized_keys /etc/rc.local
ps aux | grep -Ei 'hash|xmr|miner|stratum'
```

任何一项命中 → 停容器、导出证据、重建容器与卷。

## 与上游同步

```bash
git remote add upstream https://github.com/rachelos/we-mp-rss.git
git fetch upstream && git merge upstream/main   # 冲突集中在 template_parser.py 的 eval 调用点
```

合并后重跑 `cd core/lax && python -m unittest test_template_parser`，确认 16 项安全
测试仍然全过再发版。

## 已知残留风险（接受或自行处理）

- `apis/proxy.py` 匿名图片代理存在理论上的 DNS-rebinding TOCTOU（上游已有域名白名单+私网拒绝）。
- CORS 全域允许（JWT 在 header 中传递，实际 CSRF 面有限）。
- 登录本身依赖上游实现（限速、JWT、AK/SK）。
- Chromium/Playwright 攻击面：解析恶意文章 HTML 理论上可攻击浏览器内核——`cap_drop: ALL`
  与 noexec tmpfs 已显著降低容器内权限，但无法消除。

## 相关文档

- [精简镜像与分层拉取（NAS 友好版）](docs/slim-image.md)——弱网 NAS 拉不动 2GB 镜像时的裁剪与分层方案
