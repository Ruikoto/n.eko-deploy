# Neko One-click

面向临时 Ubuntu/Debian 云服务器的 n.eko v3 一键部署脚本。默认部署 Firefox，自动生成普通用户与管理员密码，并在完成后打印公网地址和凭据。

## 快速开始

```bash
curl -fsSL https://raw.githubusercontent.com/Ruikoto/n.eko-deploy/main/install.sh | sudo bash
```

建议先下载并查看脚本，再执行：

```bash
curl -fsSL https://raw.githubusercontent.com/Ruikoto/n.eko-deploy/main/install.sh -o /tmp/neko-install.sh
less /tmp/neko-install.sh
sudo bash /tmp/neko-install.sh
```

安装成功后终端会输出：

```text
URL:            http://203.0.113.10:18080
User password:  <random password>
Admin password: <random password>
```

## 默认配置

- Web：`18080/TCP`
- WebRTC：`56000-56100/UDP`
- 分辨率：`1280x1024@20`
- 镜像：`ghcr.io/m1k1o/neko/firefox:latest`
- 4G 主机：容器上限 `2500m`、共享内存 `1g`、最多 2 核
- 2G 主机：自动降为容器上限 `1200m`、共享内存 `512m`
- 不修改或卸载已有 Docker 数据
- `/opt/neko/.env` 权限为 `600`

脚本会识别公网 IPv4。如果公网 IP 直接绑定在网卡上，会按 n.eko 官方公网配置省略 `NAT1TO1`；如果服务器位于一层 NAT 后，会自动把公网 IP 写入 `NAT1TO1`。

## 云防火墙

脚本会在 UFW 已启用时添加规则，但云厂商安全组/Cloud Firewall 仍需允许：

```text
TCP 18080
UDP 56000-56100
```

Docker 发布端口可能绕过 UFW，因此不要把 UFW 当作云安全组的替代品。

## 自定义部署

通过环境变量覆盖默认值：

```bash
curl -fsSL https://raw.githubusercontent.com/Ruikoto/n.eko-deploy/main/install.sh \
  | sudo env \
      NEKO_HTTP_PORT=18080 \
      NEKO_SCREEN=1920x1080@20 \
      NEKO_MEMORY_LIMIT=3g \
      NEKO_SHM_SIZE=1g \
      bash
```

国内服务器可替换镜像地址：

```bash
curl -fsSL https://raw.githubusercontent.com/Ruikoto/n.eko-deploy/main/install.sh \
  | sudo env \
      NEKO_IMAGE=你的镜像地址/m1k1o/neko/firefox:latest \
      bash
```

如果公网 IP 检测失败或服务器处于特殊 NAT 后：

```bash
curl -fsSL https://raw.githubusercontent.com/Ruikoto/n.eko-deploy/main/install.sh \
  | sudo env \
      NEKO_PUBLIC_IP=203.0.113.10 \
      NEKO_NAT1TO1=203.0.113.10 \
      bash
```

## 管理命令

假设脚本保存在 `/root/neko-install.sh`：

```bash
# 拉取最新镜像并更新，保留密码
sudo bash /root/neko-install.sh update

# 查看状态和凭据
sudo bash /root/neko-install.sh status
sudo bash /root/neko-install.sh credentials

# 重新生成密码
sudo bash /root/neko-install.sh reset-passwords

# 删除 n.eko、专属网络、配置和镜像；保留 Docker
sudo bash /root/neko-install.sh uninstall
```

也可以每次直接从 GitHub 调用：

```bash
curl -fsSL https://raw.githubusercontent.com/Ruikoto/n.eko-deploy/main/install.sh \
  | sudo bash -s -- status
```

## 幂等与安全边界

- 重复执行 `install` 或 `update` 会保留已有密码。
- 如果 `/opt/neko` 已存在但不是本脚本创建，默认中止，避免覆盖其他部署。
- 如需明确接管现有部署，设置 `NEKO_ADOPT_EXISTING=1`。
- `uninstall` 只删除带本脚本标记的 `/opt/neko`，不会卸载 Docker，也不会清理其他容器、镜像或卷。
- 默认使用明文 HTTP。不要在未配置 HTTPS 时进行敏感浏览。

## 要求

- Linux x86_64/arm64；自动安装 Docker 时支持 Ubuntu/Debian。
- 至少约 1.75 GiB 内存，推荐 4 GiB。
- root 或 sudo 权限。
- 能访问 GitHub Container Registry；国内服务器可通过 `NEKO_IMAGE` 指定镜像加速地址。

## 参考

- [n.eko v3 安装文档](https://neko.m1k1o.net/docs/v3/installation)
- [n.eko 网络配置](https://neko.m1k1o.net/docs/v3/customization/networking)
- [Docker Engine 安装文档](https://docs.docker.com/engine/install/ubuntu/)
