# provision.d — 镜像重建后自动重放的幂等脚本

容器每次启动时，`/usr/local/bin/openchamber-bootstrap` 会在链接好持久状态（persist.map）之后调用
`openchamber-provision`，按文件名顺序执行两处的 `*.sh`：

1. **内置目录** `/usr/local/share/openchamber/provision.d/`（由镜像构建时从仓库 `scripts/provision/` 复制，只读）
2. **持久目录** `/home/openchamber/.config/provision.d/`
   （由 persist.map 软链到持久卷 `data/persist/home/config-provision.d/`，运行时用户可维护）

## 什么时候用

- 某个工具只需要在容器里临时探索性安装（`apt-get`、`npm -g`、下载二进制、登录配置等），
  不想为它改 Dockerfile / 重发镜像：把**幂等**的安装命令写成一个 `*.sh` 放进持久目录，
  重建后容器启动会自动重放。
- 该工具应当长期随镜像分发（版本固定、CI 可验证）时，仍然应该写进 `Dockerfile`，并在
  `.toolchain-versions` 中登记、由 CI 烟测回读。

## 约定

- 文件名排序即执行顺序；只执行扩展名为 `.sh` 的文件（`.example` / `.disabled` 不会被执行）。
- 脚本必须是**幂等的**：重复执行一次不应破坏状态（已安装就跳过）。
- 无需 `chmod +x`：入口按 shebang 选择 `bash` 或 `sh` 执行（Python 脚本用 `*.py` 不会被匹配）。
- 成功后按脚本内容的 SHA-256 记录到持久卷 `data/persist/.provision-state/`；
  内容不变则跳过，内容修改后自动重跑。失败不写标记，下次启动重试；单脚本默认超时 300 秒
  （`OPENCHAMBER_PROVISION_TIMEOUT` 可调，`0` 关闭）。
- **不要写凭据值**：AK/SK、token、密码一律从容器环境变量（compose `.env`/secret 注入）读取，
  脚本里只引用 `$ENV_NAME`；不要把凭据写进脚本、日志或 provision 标记。
- 失败或超时不会阻塞主服务启动（只打印 warning / `[FAIL]`，可在 `openchamber-doctor` 中看到）。
- 手动操作：`openchamber-provision`（执行待处理）、`openchamber-provision --check`
  （只报告 `[pending]` / `[up-to-date]`，不执行）、`openchamber-provision --force`（忽略标记全部重跑）。

## 示例

复制 `10-example.sh.example` 到持久目录并改名：

~~~bash
cp /usr/local/share/openchamber/provision.d/10-example.sh.example \
   /home/openchamber/.config/provision.d/10-example.sh
# 编辑后：
openchamber-provision --check
openchamber-provision
~~~
