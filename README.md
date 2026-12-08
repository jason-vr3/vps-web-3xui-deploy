# vps-web-3xui-deploy (`vps-deploy.sh`)

面向 **Ubuntu / Debian** VPS 的自动化建站与 **3x-ui** 部署管理脚本（`v1.2.4`）。

---

## 核心理念与架构特点

在拥有独立域名的前提下，结合 **Cloudflare Tunnel（内网隧道）** 实现更干净、隐蔽且标准的 VPS 网络架构：

- **公网仅开放标准 Web 端口 `80` 和 `443`**：VPS 对外表现为一个完整的真实 HTTPS 个人网站，所有正常网页访问与核心业务流量均走标准 `80` / `443` 端口。
- **3x-ui 面板完全隐藏在内部**：无需在 VPS 防火墙或安全组对外暴露 3x-ui 后台管理端口，通过 **Cloudflare Tunnel** 从内网隧道安全访问 3x-ui 面板。
- **Nginx 本地回落 + 证书自动续期联动**：
  - Nginx 监听 `80`（网站 & Let's Encrypt HTTP-01 自动验证/续期）和 `127.0.0.1:8443`（本地 HTTPS 站点回落目标，默认留空 `443` 给 3x-ui / Xray 入口）。
  - `acme.sh` 自动签发与续期证书到 `/root/cert/<域名>/`，续期后通过钩子脚本**自动重载 Nginx 并重启 `x-ui`**。
- **模块化整合**：一站式覆盖 **Nginx 网站 + SSL 自动续期 + Docker/Compose（可选）+ 3x-ui 面板** 的安装、体检、更新、改域名/改端口与安全卸载。

```text
公网访客 ──► [VPS 80 / 443 标准网页端口]
                ├── 80  ──► Nginx（真实站点 & ACME 证书自动续期）
                └── 443 ──► 3x-ui / Xray 入口
                              └── 正常网页访问回落 ──► Nginx (127.0.0.1:8443 SSL 真实网站)

管理员   ──► [Cloudflare Tunnel 隧道] ──► VPS 内部 3x-ui 面板（不对外开放面板端口）
```

---

## 一键安装与使用

以 `root` 用户登录 VPS 后执行以下命令即可下载并启动交互式部署向导：

```bash
curl -fsSL https://raw.githubusercontent.com/jason-vr3/vps-web-3xui-deploy/main/vps-deploy.sh -o /usr/local/bin/vps-deploy && chmod +x /usr/local/bin/vps-deploy && bash /usr/local/bin/vps-deploy
```

> 也可使用单行流式启动（会自动落地为全局命令）：
> ```bash
> bash <(curl -fsSL https://raw.githubusercontent.com/jason-vr3/vps-web-3xui-deploy/main/vps-deploy.sh)
> ```

首次运行后会自动注册全局快捷命令 **`vps`**（软链至 `/usr/local/bin/vps-deploy`），之后在任意目录直接输入：
- **`vps`** —— 随时打开状态看板与管理面板
- **`x-ui`** —— 直接进入 3x-ui 原生管理菜单

---

## 主要功能一览

### 1. 智能预检与防踩坑部署
- **APT / DPKG 占锁自动等待**：识别 `unattended-upgrades` 等后台更新进程，自动等待释放并修复异常中断的 `dpkg` 状态。
- **端口冲突诊断**：精准识别 `80`、`443`、回落端口（默认 `8443`）、SSH 与 3x-ui 面板端口占用，自动避让或提供一键处理。
- **域名与签发前自检**：自动清洗误输入的协议/路径、比对本机公网 IPv4/IPv6 与 DNS A/AAAA 记录、先跑 HTTP-01 探针再申请证书，并自动询问 UFW 放行 `80`/`443`。
- **兼容适配**：自动区分 Ubuntu / Debian 官方 Docker 源，自动适配 Nginx `< 1.25.1` 与 `≥ 1.25.1` 的 HTTP/2 语法，自动适配 `sites-enabled` 与 `conf.d`。

### 2. 域名与端口安全管理（零限频浪费）
- **三层防重签保护**：
  - **L1** 本地 `/root/cert/<域名>/` 有效正式证书直接复用；
  - **L2** `acme.sh` 本地仓库缓存命中直接导出恢复（切回旧域名零配额消耗）；
  - **L3** 签发历史限频守卫 + Let's Encrypt **Staging 预演测试**（不消耗正式限频）。
- **事务化修改域名**：新域名验证全部跑通前绝不改动旧站点与配置，失败自动回滚；支持一键同步 3x-ui 面板证书，并提供旧域名 **停用归档 / 彻底清理 / 共存过渡** 3 种处理模式。
- **安全改端口**：支持修改 Nginx 本地回落端口（零证书消耗、自动回滚）与 3x-ui 面板端口（冲突检测 + UFW 联动）。

### 3. 日常运维、体检与安全卸载
- **可选「已有软件与版本差异体检」**：独立只读检查现有 Nginx/Docker/Certbot/3x-ui 来源、版本与重复冲突，按需预处理。
- **模块化管理与更新**：支持 4 大模块独立安装、重装、启停、更新与卸载，升级/卸载 3x-ui 前自动备份 `/etc/x-ui/x-ui.db`。
- **安全分级一键卸载**：`UNINSTALL` 二次确认，可选保留网站目录 `/var/www/<域名>`、证书与数据库备份，按依赖逆序彻底清理并二次校验。

---

## 常用快捷命令

| 命令 | 说明 |
|---|---|
| `vps` | 打开交互式状态看板与管理菜单 |
| `vps install [域名]` | 一键检查并完整部署（支持断点续装） |
| `vps status` | 查看 4 大模块运行状态、证书剩余天数与端口占用 |
| `vps check` | 深度健康检查（APT 锁、DNS、防火墙、端口、本机回落测试） |
| `vps audit` | 已有软件与版本差异体检（来源/版本/重复冲突检测） |
| `vps domain [新域名]` | 事务化修改站点域名（防重签 + 旧域名 3 模式处理） |
| `vps port [新端口]` | 修改 Nginx 本地回落端口（不重新申请证书） |
| `vps xui-port [新端口]` | 修改 3x-ui 面板登录端口 |
| `vps ports` | 查看 SSH / 80 / 443 / 回落 / 3x-ui 关键端口全景 |
| `vps info` | 查看可直接填入 3x-ui 的证书路径与回落地址 |
| `vps test-cert [域名]` | Let's Encrypt Staging 预演签发（零配额消耗） |
| `vps renew [--force]` | 手动触发证书续期检查 |
| `vps update [--all]` | 更新已安装模块 |
| `vps uninstall` | 安全分级完整一键卸载 |

---

## 关键文件路径

- 快捷命令：`/usr/local/bin/vps` → `/usr/local/bin/vps-deploy`
- 持久化配置：`/etc/vps-deploy/config.env`
- 证书签发历史：`/etc/vps-deploy/cert-history.log`
- 运行日志：`/var/log/vps-deploy.log`
- 证书路径：`/root/cert/<域名>/fullchain.pem`、`privkey.pem`
- 续期联动重载脚本：`/usr/local/bin/vps-cert-reload.sh`
- 网站根目录：`/var/www/<域名>/`
