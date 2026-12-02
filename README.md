# OpenChamber Docker

[![CI](https://github.com/wx2020/openchamber-docker/actions/workflows/ci.yml/badge.svg)](https://github.com/wx2020/openchamber-docker/actions/workflows/ci.yml)
[![GHCR](https://img.shields.io/badge/GHCR-available-2496ED?logo=docker&logoColor=white)](https://github.com/wx2020/openchamber-docker/pkgs/container/openchamber-docker)
[![Upstream](https://img.shields.io/badge/upstream-openchamber-66800B)](https://github.com/openchamber/openchamber)

一个面向 Docker 的 [OpenChamber](https://github.com/openchamber/openchamber) 发布包装仓库。镜像构建时从上游 OpenChamber 仓库拉取指定版本，经过 GitHub Actions 构建后只发布到 GitHub Container Registry（GHCR）。

> 本项目不是 OpenChamber 上游代码的分叉。OpenChamber 的功能、许可证和运行行为由上游项目决定；本仓库负责 Docker 镜像、Compose 配置和 GHCR 发布流程。

## 当前支持范围

| 项目 | 当前值 |
| --- | --- |
| 镜像 | ghcr.io/wx2020/openchamber-docker |
| 当前 OpenChamber 版本 | 2.7.0 |
| 发布架构 | linux/amd64（x86_64） |
| 服务端口 | 3000 |
| 默认镜像标签 | latest |
| 运行方式 | Docker Engine + Docker Compose v2 |
| 捆绑的云 CLI | hcloud（华为云 KooCLI），跟随上游 latest，实际版本见 Release notes |

当前没有发布 arm64 或其他架构的镜像。ARM 设备即使配置了 QEMU 模拟，也不属于本项目当前承诺的支持范围。

## 快速开始

### 1. 准备目录和配置

~~~bash
git clone https://github.com/wx2020/openchamber-docker.git
cd openchamber-docker
cp .env.example .env
~~~

编辑 .env，至少设置一个足够长且唯一的 UI 密码：

~~~dotenv
OPENCHAMBER_UI_PASSWORD=请替换成高强度随机密码
~~~

Linux/macOS 可以直接生成密码：

~~~bash
openssl rand -base64 32
~~~

PowerShell 可以使用：

~~~powershell
[Convert]::ToBase64String((1..32 | ForEach-Object { Get-Random -Maximum 256 }))
~~~

.env 只用于本机配置，已被 .gitignore 忽略；不要把密码或 Cloudflare token 提交到 Git。

### 2. 拉取并启动

~~~bash
docker compose pull
docker compose up -d
docker compose logs -f openchamber
~~~

浏览器打开 http://127.0.0.1:3000，使用 .env 中的密码登录。

停止服务但保留数据：

~~~bash
docker compose down
~~~

### 3. Windows PowerShell

~~~powershell
git clone https://github.com/wx2020/openchamber-docker.git
Set-Location openchamber-docker
Copy-Item .env.example .env
notepad .env
docker compose pull
docker compose up -d
~~~

Docker Desktop 需要启用 Linux containers。首次启动前请确认 Docker Desktop 分配了足够的 CPU、内存和磁盘空间，因为 OpenChamber 镜像包含 Bun、Node.js、OpenCode CLI 以及 Web 构建产物。

## 版本和镜像标签

每个上游版本对应一个本仓库版本。发布版本以 `official-stable` 分支根目录的 VERSION 文件为准（当前 2.7.0）。发布 v2.7.0 时，Actions 会生成以下 GHCR 标签：

~~~text
ghcr.io/wx2020/openchamber-docker:2.7.0
ghcr.io/wx2020/openchamber-docker:2.7
ghcr.io/wx2020/openchamber-docker:2
ghcr.io/wx2020/openchamber-docker:latest
~~~

生产环境建议固定完整版本，而不是使用会随发布变化的 latest：

~~~dotenv
OPENCHAMBER_IMAGE=ghcr.io/wx2020/openchamber-docker:2.7.0
~~~

镜像捆绑的 OpenCode CLI 版本由构建时解析决定：取 npm 上所选包的 `latest` 标签（OpenChamber 2.x 用 `@opencode/cli`，1.x 用 `opencode-ai`），OpenChamber 2.x 要求 OpenCode 2.0.20 及以上、主版本必须为 2，不满足时构建直接失败；npm 不可用时才会回退到上游 Dockerfile 的 pin。每次发布会在 Release notes 中写明捆绑的 CLI 包与版本，镜像 label `org.openchamber.opencode.version` 也可查询。

镜像捆绑的其他工具链（Bun、Node.js、Python、Go、Rust、Gradle、gh、tea）同样在构建时解析：`scripts/resolve-toolchain.py` 读取 Dockerfile 里的**族基线**（Node 24、Python 3.13、Go 1.27、Gradle 8），再把每个族解析到当前最新的 patch 版本，结果作为 build-arg 传入并写进镜像的 `/home/openchamber/.toolchain-versions`。要跨族升级（如 Gradle 9、API 36）时修改 Dockerfile 的 ARG 主版本即可。Android SDK 的 platform/build-tools 是人工维护项，当前统一为 Android 16（API 36）、build-tools 36.0.0。

更新版本时，修改 .env 后执行：

~~~bash
docker compose pull
docker compose up -d
~~~

配置和工作区都在宿主机挂载目录中，更新镜像不会删除这些数据。升级前仍建议备份 data/。

## 数据目录和权限

Compose 会把以下目录挂载到容器。不要把这些目录加入 Git：

| 宿主机目录 | 容器目录 | 内容 |
| --- | --- | --- |
| data/openchamber | /home/openchamber/.config/openchamber | OpenChamber 配置、登录和应用状态 |
| data/opencode/share | /home/openchamber/.local/share/opencode | OpenCode 持久化数据 |
| data/opencode/state | /home/openchamber/.local/state/opencode | OpenCode 运行状态 |
| data/opencode/config | /home/openchamber/.config/opencode | OpenCode 配置和 provider 设置 |
| data/ssh | /home/openchamber/.ssh | SSH 密钥和 known_hosts |
| data/hcloud（可选，默认不挂载） | /home/openchamber/.hcloud | hcloud 的 profile 和隐私声明确认状态 |
| workspaces | /home/openchamber/workspaces | 供 OpenChamber 使用的项目目录 |

镜像中的进程使用 UID/GID 1000:1000。Linux 主机如果遇到写入权限错误，可以先执行：

~~~bash
mkdir -p data/openchamber data/opencode/{share,state,config} data/ssh workspaces
sudo chown -R 1000:1000 data workspaces
~~~

只把确实需要使用的项目放入 workspaces。挂载 SSH 目录前请确认宿主机上的密钥权限符合 SSH 要求，并注意容器内的 OpenChamber 将可以使用这些凭据。

## 可选配置

### 连接宿主机上的 OpenCode 服务

复制 docker-compose.override.example.yml：

~~~bash
cp docker-compose.override.example.yml docker-compose.override.yml
~~~

示例会让 OpenChamber 使用宿主机上的 http://host.docker.internal:4096，并跳过容器内 OpenCode 的启动。也可以直接在 override 文件里修改地址。

### Cloudflare Tunnel

上游支持 quick、managed-remote 和 managed-local 三种 Cloudflare tunnel 模式。请根据上游文档配置 OPENCHAMBER_TUNNEL_PROVIDER、OPENCHAMBER_TUNNEL_MODE 等变量；managed-remote 模式还需要 hostname 和 token。

不要把 tunnel token 放进公开仓库。建议仅保存在本机 .env 或部署平台的 secret 中。将服务暴露到公网时，必须保留 OPENCHAMBER_UI_PASSWORD，并额外配置 HTTPS、访问控制和备份策略。

### 启用华为云 KooCLI（hcloud）

镜像自带华为云官方命令行工具 **KooCLI（命令 `hcloud`）**，可直接操作云解析 DNS 等全部华为云 API。镜像跟随华为云 `/cli/latest/` 构建通道，每次构建打包当时的版本；实际版本会写进 Release notes，容器内也可直接查：

~~~bash
cat /home/openchamber/.hcloud-version
~~~

常用查询：
~~~bash
hcloud DNS ListPublicZones --cli-region=cn-north-4
hcloud DNS ListRecordSetsByZone --cli-region=cn-north-4 --zone_id=<zone-id>
~~~

认证走 IAM 子用户的 AK/SK（`hcloud` 没有用户名密码登录）：

~~~bash
# 交互式写入 profile（落到容器内的 ~/.hcloud）
hcloud configure init

# 或完全免落盘，每次直传（适合脚本/CI）
hcloud DNS ListPublicZones --cli-region=cn-north-4 \
  --cli-access-key="$AK" --cli-secret-key="$SK"
~~~

注意事项：

- 首次运行会有隐私声明确认（交互 y/N）；脚本里可写 `echo y | hcloud ...`。该确认状态记录在 `~/.hcloud/config.json`。
- AK/SK 在 `~/.hcloud` 中是加密存储的，但 `~/.hcloud` **不在持久化卷里**，容器重建后 profile 会丢失。需要保留请用 override 追加卷：

  ~~~yaml
  services:
    openchamber:
      volumes:
        - ./data/hcloud:/home/openchamber/.hcloud
  ~~~

- 不持久化时，推荐把 AK/SK 放 600 权限文件（例如已挂载的 `data/ssh`）并用免落盘方式调用，重建后无需恢复 profile。
- 子用户需挂载 DNS 权限（`DNS ReadOnlyAccess` / `DNS FullAccess`），否则 API 返回 403。

### 启用 oh-my-opencode

在 docker-compose.override.yml 中加入：

~~~yaml
services:
  openchamber:
    environment:
      OH_MY_OPENCODE: "true"
~~~

上游环境变量的完整说明请以 [OpenChamber 上游文档](https://github.com/openchamber/openchamber) 为准。

## 从源码构建

正常使用不需要本地构建。需要验证某个上游分支或提交时，可以使用 Docker Buildx；构建目标必须明确为 linux/amd64：

~~~bash
docker buildx build \
  --platform linux/amd64 \
  --build-arg OPENCHAMBER_REF=v2.2.0 \
  --build-arg OPENCHAMBER_VERSION=2.2.0 \
  --tag ghcr.io/wx2020/openchamber-docker:local \
  --load .
~~~

OPENCHAMBER_REF 可以是上游 Git tag 或分支名。正式发布使用与 VERSION 相同的上游版本 tag，以保证发布版本可复现。构建过程中会下载上游源代码和依赖，首次构建可能需要较长时间。

可选 build-arg：`OPENCODE_PACKAGE`（OpenCode CLI 的 npm 包名）默认 `auto`，按 OPENCHAMBER_VERSION 主版本自动选择（2.x 用 `@opencode/cli`，1.x 用 `opencode-ai`）；`OPENCODE_VERSION` 不传时安装所选包的 latest。其余 `BUN_VERSION`、`NODE_VERSION`、`PYTHON_VERSION`、`GO_VERSION`、`RUST_VERSION`、`GRADLE_VERSION`、`GH_VERSION`、`TEA_VERSION` 与 `ANDROID_*_VERSION` 不传时使用 Dockerfile 里的默认值（本地兜底），CI/Release 会用 `scripts/resolve-toolchain.py` 解析出的族内最新值覆盖。

## GitHub Actions 发布流程

工作流位于 .github/workflows：

1. Pull request、v* tag 或手动执行 CI 时运行 test。
2. test 校验版本文件、Compose 配置，用 `scripts/resolve-toolchain.py` 解析各工具链族内最新版本与 OpenCode CLI（npm `latest`，校验 2.x 必须 >= 2.0.20）并作为 build-arg 构建 linux/amd64 镜像，烟测会回读 `/home/openchamber/.toolchain-versions` 与 `node/go/gh --version`，实测值与解析值不一致即失败。
3. v* tag 触发且 test 成功后进入可复用的 Release workflow；上游自动同步则通过 workflow_dispatch 启动同一发布流程。
4. 手动执行 Manual stable release 时，从 main 同步或创建 official-stable，再启动 Release workflow。
5. Release workflow 再次验证版本与 CLI 兼容性，用同一份解析结果构建并推送 GHCR 镜像，然后创建 GitHub Release。notes 里的工具链版本取自镜像内 `/home/openchamber/.toolchain-versions`，hcloud 版本同样从镜像回读，因此不会与实际镜像脱节。
6. 镜像只推送到 ghcr.io/wx2020/openchamber-docker，不会发布到 Docker Hub。

上游稳定版本同步工作流每天 UTC 05:17 检查 OpenChamber 最新稳定 Release。发现比 `official-stable` 分支中的 VERSION 更新的三段式版本时，工作流会将最新 `main` 合入 `official-stable`，写入新的 VERSION，再以该分支启动 Release workflow 构建并推送 GHCR 镜像；不会直接写入受保护的 `main`。因此 Dockerfile、Compose 和工作流修复会随下一次上游版本同步进入发布分支。没有新版本时不会产生提交或构建。也可以在 Actions 中手动运行 Sync upstream release。

手动发布稳定版本的维护者流程：

~~~bash
# 将 Dockerfile、Compose 或工作流修改合并到 main
# 然后在 GitHub Actions 中运行 Manual stable release，并选择 main
~~~

Manual stable release 会执行以下逻辑：

- official-stable 不存在时，从 main 创建它。
- official-stable 存在时，将 main 的最新修改合入它。
- official-stable 有合法 VERSION 时，继续发布该版本。
- official-stable 没有合法 VERSION 时，使用上游最新稳定 Release。
- 准备完成后从 official-stable 启动 Release workflow，构建并发布镜像。

仓库保护规则应要求通过 Pull Request 合并 main 上的功能和工作流修改；稳定发布分支由工作流维护。

> **改workflow 时的注意事项**：把 main 合入 official-stable 会一并带上 `.github/workflows/` 的内容，而默认 `GITHUB_TOKEN` 没有 `workflow` scope，GitHub 会拒绝这类 push（`refusing to allow a GitHub App to create or update workflow`）。只要main 上的 workflow 文件与 official-stable 保持一致，日常同步即可正常工作；一旦修改了 workflow 文件，本次同步需用带 `workflow` scope 的 token（本机 `gh` 亦可）手动推送 official-stable，之后两分支一致，同步即恢复正常。

## 常见问题

### OpenCode X is installed. OpenChamber requires OpenCode 2.0.20 or newer

OpenChamber 2.x 只支持 OpenCode 2.x（CLI 包 `@opencode/cli`），旧包 `opencode-ai` 永远是 1.x 线，两者不通用。若运行中的镜像捆绑了 1.x CLI，拉取最新镜像重建即可；从源码构建时按上文 build-arg 说明传入正确的 `OPENCODE_PACKAGE` / `OPENCODE_VERSION`。

### OPENCHAMBER_UI_PASSWORD 未设置

Compose 会故意拒绝在没有密码时启动，因为 Docker 会把服务绑定到可映射的 0.0.0.0。确认当前目录存在 .env，且其中包含非空的 OPENCHAMBER_UI_PASSWORD。

### no matching manifest for linux/arm64

这是预期结果：当前 GHCR 只提供 linux/amd64。请在 amd64/x86_64 主机上运行，或等待本项目明确发布 ARM64 支持。

### 容器启动后无法写入工作区

确认宿主机目录存在，并检查其所有者是否允许 UID/GID 1000:1000 写入：

~~~bash
sudo chown -R 1000:1000 data workspaces
~~~

### GHCR 拉取权限错误

公开包可以直接拉取；私有包需要先登录：

~~~bash
echo "$GITHUB_TOKEN" | docker login ghcr.io -u YOUR_GITHUB_USER --password-stdin
~~~

不要在 shell 历史、日志或仓库文件中暴露 token。

## 上游、许可证和责任范围

- 上游项目：[openchamber/openchamber](https://github.com/openchamber/openchamber)
- 上游 Compose 参考：[docker-compose.yml](https://github.com/openchamber/openchamber/blob/main/docker-compose.yml)
- 上游许可证：MIT；请以其仓库中的许可证为准。
- 本包装仓库许可证：见 LICENSE。

本仓库不改变 OpenChamber 的账号、provider、SSH 或工作区安全边界。部署者需要自行负责密码、token、SSH 密钥、网络暴露、数据备份和运行环境安全。
