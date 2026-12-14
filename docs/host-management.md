# 宿主机管理部署与验收

普通文件操作和 Terminal 使用部署指定用户。宿主机查询通过 Unix socket 连接 systemd 服务。

## 安装

~~~bash
sudo bash deploy/host-agent/install.sh fred
sudo python3 /opt/xingxun-host-agent/configure.py \
  --container 完整容器ID \
  --nginx-file managed.conf \
  --file /etc/受管目录/指定文件
sudo systemctl restart xingxun-host-agent
~~~

向导输入管理员审批密码。AiOps 数据库中也需要管理员账号。部署时通过现有 ADMIN_USERNAME / ADMIN_PASSWORD 初始化，密码由部署者输入。测试实例的管理员用户名为 admin。

容器按指定用户 UID/GID 运行，增加只读挂载 /run/xingxun-host-agent，并设置 HOST_AGENT_SOCKET=/run/xingxun-host-agent/control.sock。配置文件 /etc/xingxun-host-agent.json 由 root 持有，权限 0600。

## 授权范围

客户端账号菜单支持在普通用户与管理员账号之间切换。管理员通过“宿主机文件”从 / 浏览目录，读取和保存通过宿主机密码复核。退出后回到普通用户权限。

部署者可在配置向导增加 --full-host，开放普通宿主机文件和完整容器 ID 的管理。该模式会生成 systemd override，允许宿主机服务写入整机文件，仍需每次审批。/proc、/sys、/dev、/run 和符号链接路径不进入文件编辑流程。修改后执行 systemctl daemon-reload 并重启宿主机服务。

- managed_containers 保存完整容器 ID，允许启动、停止、重启和删除。
- nginx_directory 指定配置目录，managed_nginx_files 指定可修改文件。
- managed_files 指定可提权读取、保存的绝对路径。
- allow_ssh_stop 默认 false。部署者启用前需要准备其他管理通道。
- nginx_check、nginx_reload 可由 root 配置为固定参数列表，支持独立容器化 Nginx。

受管写入目录由 root 控制，拒绝符号链接。为 systemd 服务增加对应目录的 ReadWritePaths override，执行 daemon-reload 并重启。

## 客户端流程

连接后点击管理员登录。会话一小时过期。每次写操作展示具体内容并重新输入密码。API 和宿主机分别校验，宿主机凭据绑定操作内容，60 秒有效，消费后失效。

Docker、SSH 写操作使用本次授权。Nginx 编辑保存时确认全文和版本，检查失败恢复旧配置。宿主机文件入口分别批准读取和保存。操作记录显示执行 ID 与 completed、failed、executing、unknown 状态。

取消不会执行。超时后查询操作记录，服务重启后未确定的执行标记 unknown，核对实际目标状态后再申请新操作。

## 测试与维护

SQLite 使用 WAL 和 FULL 同步，应用连接池串行访问数据库。持久数据目录应放在同步写入延迟较低的存储上。192.168.50.108 的运行数据库已迁移到 /var/lib/xingxun-aiops-fred/data，容器仍通过 /data/playground.sqlite3 访问；原 /home/fred 下的数据和旧容器保留作为回滚备份。

192.168.50.108 的隔离验收覆盖 fred UID/GID、SSH 状态、Docker 列表、专用容器审批重启、Nginx 保存重载和错误配置恢复、root 文件保存、版本冲突和审批重放拒绝。SSH 启动授权已验证，测试配置拒绝停止 SSH。

~~~bash
sudo systemctl status xingxun-host-agent
sudo journalctl -u xingxun-host-agent
~~~

升级前保留应用二进制、配置和数据库备份。回滚时恢复应用包、宿主机服务文件与 Nginx 上游地址，再重启。新增数据库表可保留。卸载先断开容器 socket 挂载，再停止、禁用服务，保留审计记录。
