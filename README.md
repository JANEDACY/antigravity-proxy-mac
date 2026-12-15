# Antigravity Proxy for macOS

专为 macOS（Apple Silicon）打造的 **Google Antigravity 免 TUN 透明代理注入工具**，包含两套可配合使用的形态：

1. **内嵌 Antigravity 插件（`View Usage & Proxy`）**：作为原生 MCP App 真正嵌在 Antigravity 2.0 的**右侧辅助面板**与**左侧导航栏**中，时刻自动刷新显示输入 Token、Prompt Cache 命中（`cache_read_tokens`）、缓存命中率与输出 Token，并内置代理设置、端口扫描、连通性检测与实时日志。
2. **macOS 外部启动器与菜单栏应用（`AntigravityProxy.app`）**：在启动 Antigravity 之前完成 APFS CoW 复制、重签名与 `DYLD_INTERPOSE`（`libantigravity_proxy.dylib`）注入，解决**校内 VPN（如 EasyConnect）与个人代理软件（如 iKuuuVPN / Clash）开启 TUN 时互相打架**的问题。

---

## 核心特性

- **时刻可见的 View Usage 内嵌面板**：支持挂载在 Antigravity 右侧辅助面板（`+` -> **View Usage**）与左侧导航栏（**View Usage & Proxy**），顶部实时条每 2.5 秒自动刷新最新会话输入、缓存命中、命中率与输出 Token。
- **DYLD_INTERPOSE 透明注入（免开 TUN）**：`libantigravity_proxy.dylib` 拦截 `getaddrinfo` / `freeaddrinfo` / `connect`，原生支持 SOCKS5（含 RFC 1929 账密认证）与 HTTP CONNECT（含 Basic 认证）。
- **跨进程共享 FakeIP（`198.18.0.0/15`）**：通过共享内存 `fakeip.shm` 在 Electron 主进程与 Go `language_server` 子进程间同步域名映射，避免底层直连 DNS 绕过代理。
- **不修改原版 `/Applications/Antigravity.app`**：使用 APFS Copy-on-Write (`cp -cR`) 克隆到 `~/Library/Application Support/AntigravityProxy/Runtime/Antigravity.app` 后由内向外重签，配合 Patch Guard 在原版升级后自动同步。
- **本地端口自动探测**：开箱支持 iKuuuVPN（`12002`）、Clash / Clash Verge / Mihomo（`7890`、`7897`、`7891`、`7892`、`7893`）、v2ray/Xray（`10808`、`10809`）、sing-box（`2080`）、Surge（`6152`、`6153`）。

---

## 环境要求

- macOS 14.0+（Apple Silicon arm64）
- Xcode Command Line Tools（`clang`、`swiftc`、`codesign`）
- Node.js 20+（用于构建与运行内嵌 MCP App 插件）
- 已安装官方原版 `/Applications/Antigravity.app`

---

## 快速构建与安装

```bash
git clone https://github.com/JANEDACY/antigravity-proxy-mac.git
cd antigravity-proxy-mac

# 1. 安装内嵌在 Antigravity 中的「View Usage & Proxy」插件
make install-plugin

# 2. 构建并安装外部免 TUN 启动器 /Applications/AntigravityProxy.app
make build
make test
make install
```

---

## 使用方法

### 一、在 Antigravity 内一直显示「View Usage」
1. 运行 `make install-plugin` 后，插件会安装到 `~/.gemini/config/plugins/antigravity-proxy/`。
2. 在 Antigravity 右侧辅助面板点击 **`+` -> `View Usage`**，即可将实时 Token 与缓存面板固定在右侧边栏；也可以从左侧边栏进入 **View Usage & Proxy** 全屏视图，或在对话里直接说“打开 View Usage”。
3. 顶部实时条会持续展示当前会话的：
   - **活跃输入**：`新增未缓存 + 命中缓存`
   - **命中缓存**：`cache_read_tokens`
   - **命中率**：`命中缓存 / 总输入`
   - **输出 Token**：`output_tokens`
4. 切换到面板内的 **`Proxy & Logs`** 标签页，可以直接扫描端口、检测出口 IP、修改代理配置（1 秒内热生效）和查看实时代理日志。

### 二、让校内 VPN 和个人代理不打架（3 步走）
1. **校内 VPN**：正常连接，无需改动（内网段 `10.x.x.x`、`172.16.x.x`、`192.168.x.x` 自动直连）。
2. **自己的代理软件（如 iKuuuVPN / Clash）**：打开并选好节点，**关闭「TUN 模式 / 虚拟网卡模式」**。
3. 退出原版 Antigravity（`Cmd + Q`），打开 `/Applications/AntigravityProxy.app`，点击 **「启动代理版 Antigravity」** 即可。

---

## 目录结构

```text
antigravity-proxy-mac/
├── dylib/                           # C 语言 DYLD_INTERPOSE 透明代理动态库与测试
├── app/                             # macOS 原生 SwiftUI 启动器与菜单栏应用
├── plugin/                          # 内嵌 Antigravity 插件 (MCP Server + 单文件 HTML MCP App)
│   ├── plugin.json
│   ├── mcp_config.json
│   ├── assets/logo.svg
│   ├── skills/view-usage/SKILL.md
│   └── src/                         # server.mjs, usage_reader.mjs, proxy_service.mjs, ui/
├── resources/
├── scripts/
├── Makefile
├── LICENSE
└── README.md
```

---

## 致谢与协议

- 核心思路参考了 Windows 端开源项目 [yuaotian/antigravity-proxy](https://github.com/yuaotian/antigravity-proxy)。
- 本项目基于 [MIT License](LICENSE) 开源。
