import { execFile } from "node:child_process";
import fs from "node:fs/promises";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

const SUPPORT_DIR = path.join(os.homedir(), "Library", "Application Support", "AntigravityProxy");
const CONFIG_PATH = path.join(SUPPORT_DIR, "config.json");
const LOG_PATH = path.join(SUPPORT_DIR, "proxy.log");
const RUNTIME_DIR = path.join(SUPPORT_DIR, "Runtime");
const RUNTIME_APP_PATH = path.join(RUNTIME_DIR, "Antigravity.app");
const VERSION_STAMP_PATH = path.join(RUNTIME_DIR, "version.stamp");
const SOURCE_APP_PATH = "/Applications/Antigravity.app";
const INSTALLER_APP_CLI = "/Applications/AntigravityProxy.app/Contents/MacOS/AntigravityProxy";

export const DEFAULT_CONFIG = {
  enabled: true,
  type: "socks5",
  host: "127.0.0.1",
  port: 7890,
  username: "",
  password: "",
  fakeIpEnabled: true,
  timeoutMs: 8000,
  bypassDomains: ["localhost", "127.0.0.1", "local", "internal"],
  autoWatchUpdates: true,
};

export const KNOWN_PORTS = [
  { port: 12002, label: "iKuuuVPN SOCKS5 端口", suggestedType: "socks5" },
  { port: 7890, label: "Clash / Mihomo 混合端口", suggestedType: "socks5" },
  { port: 7897, label: "Clash Verge Rev 默认端口", suggestedType: "socks5" },
  { port: 7891, label: "Clash SOCKS5 端口", suggestedType: "socks5" },
  { port: 7892, label: "Clash / Mihomo 备用端口", suggestedType: "socks5" },
  { port: 7893, label: "Mihomo Party 备用端口", suggestedType: "socks5" },
  { port: 10808, label: "v2ray / Xray SOCKS5", suggestedType: "socks5" },
  { port: 10809, label: "v2ray / Xray HTTP", suggestedType: "http" },
  { port: 2080, label: "sing-box / Nekoray", suggestedType: "socks5" },
  { port: 6152, label: "Surge HTTP", suggestedType: "http" },
  { port: 6153, label: "Surge SOCKS5", suggestedType: "socks5" },
];

export class ProxyService {
  async readConfig() {
    try {
      const raw = await fs.readFile(CONFIG_PATH, "utf8");
      const parsed = JSON.parse(raw);
      return { ...DEFAULT_CONFIG, ...parsed };
    } catch {
      return { ...DEFAULT_CONFIG };
    }
  }

  async saveConfig(patch) {
    const current = await this.readConfig();
    const next = {
      ...current,
      ...patch,
      port: Number(patch.port ?? current.port) || 7890,
      timeoutMs: Math.min(60000, Math.max(500, Number(patch.timeoutMs ?? current.timeoutMs) || 8000)),
      type: patch.type === "http" ? "http" : patch.type === "socks5" ? "socks5" : current.type,
      host: String(patch.host ?? current.host).trim() || "127.0.0.1",
    };
    if (typeof patch.bypassDomains === "string") {
      next.bypassDomains = patch.bypassDomains
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean);
    }
    await fs.mkdir(SUPPORT_DIR, { recursive: true });
    const tmpPath = `${CONFIG_PATH}.tmp.${process.pid}`;
    await fs.writeFile(tmpPath, JSON.stringify(next, null, 2) + "\n", "utf8");
    await fs.rename(tmpPath, CONFIG_PATH);
    return next;
  }

  tcpProbe(host, port, timeoutMs = 250) {
    return new Promise((resolve) => {
      const start = Date.now();
      const socket = new net.Socket();
      let settled = false;
      const done = (reachable) => {
        if (settled) return;
        settled = true;
        socket.destroy();
        resolve({
          reachable,
          latencyMs: reachable ? Math.max(1, Date.now() - start) : null,
        });
      };
      socket.setTimeout(timeoutMs);
      socket.once("connect", () => done(true));
      socket.once("timeout", () => done(false));
      socket.once("error", () => done(false));
      socket.connect(port, host === "localhost" ? "127.0.0.1" : host);
    });
  }

  async scanPorts(hostOverride) {
    const cfg = await this.readConfig();
    const host = (hostOverride || cfg.host || "127.0.0.1").trim();
    const results = await Promise.all(
      KNOWN_PORTS.map(async (item) => {
        const probe = await this.tcpProbe(host, item.port, 250);
        return {
          ...item,
          host,
          reachable: probe.reachable,
          latencyMs: probe.latencyMs,
        };
      })
    );
    return results;
  }

  async curlCheck(url, proxyArgs, captureBody = false) {
    const args = [
      "-sS",
      "--max-time",
      "8",
      "--connect-timeout",
      "5",
      "-o",
      captureBody ? "-" : "/dev/null",
      "-w",
      "\n%{http_code} %{time_total}",
      ...proxyArgs,
      url,
    ];
    try {
      const { stdout } = await execFileAsync("/usr/bin/curl", args, {
        timeout: 10000,
        maxBuffer: 1024 * 1024,
      });
      const lines = stdout.split("\n");
      const meta = lines.pop() || "";
      const [codeStr, secStr] = meta.trim().split(/\s+/);
      const code = Number(codeStr) || 0;
      const ms = Math.round((Number(secStr) || 0) * 1000);
      const body = lines.join("\n");
      return {
        ok: code >= 200 && code < 500,
        code,
        ms,
        body,
        detail: `HTTP ${code} · ${ms} ms`,
      };
    } catch (err) {
      return {
        ok: false,
        code: 0,
        ms: 0,
        body: "",
        detail: err.stderr?.trim() || err.message || "连接超时或失败",
      };
    }
  }

  async checkConnectivity(configOverride) {
    const cfg = configOverride || (await this.readConfig());
    const proxyArgs = [];
    if (cfg.enabled) {
      if (cfg.type === "http") {
        proxyArgs.push("--proxy", `http://${cfg.host}:${cfg.port}`);
      } else {
        proxyArgs.push("--socks5-hostname", `${cfg.host}:${cfg.port}`);
      }
      if (cfg.username) {
        proxyArgs.push("--proxy-user", `${cfg.username}:${cfg.password || ""}`);
      }
    }

    let egressIP = "未知";
    let location = "";
    const trace = await this.curlCheck("https://www.cloudflare.com/cdn-cgi/trace", proxyArgs, true);
    let ipCode = trace.code;
    let ipMs = trace.ms;
    let ipDetail = trace.detail;

    if (trace.code === 200) {
      for (const line of trace.body.split("\n")) {
        if (line.startsWith("ip=")) egressIP = line.slice(3).trim();
        else if (line.startsWith("loc=")) location = line.slice(4).trim();
      }
    }

    if (egressIP === "未知") {
      const ipify = await this.curlCheck("https://api.ipify.org?format=json", proxyArgs, true);
      ipCode = ipify.code;
      ipMs = ipify.ms;
      ipDetail = ipify.detail;
      if (ipify.code === 200) {
        try {
          const j = JSON.parse(ipify.body);
          if (j.ip) egressIP = j.ip;
        } catch {}
      }
    }

    if (!location) {
      const ipinfo = await this.curlCheck("https://ipinfo.io/json", proxyArgs, true);
      if (ipinfo.code === 200) {
        try {
          const j = JSON.parse(ipinfo.body);
          if (egressIP === "未知" && j.ip) {
            egressIP = j.ip;
            ipCode = ipinfo.code;
            ipMs = ipinfo.ms;
          }
          location = [j.country, j.city, j.org].filter(Boolean).join(" · ");
        } catch {}
      }
    }

    const [oauth, gemini] = await Promise.all([
      this.curlCheck("https://oauth2.googleapis.com", proxyArgs, false),
      this.curlCheck("https://generativelanguage.googleapis.com", proxyArgs, false),
    ]);

    return {
      checkedAt: new Date().toISOString(),
      config: { type: cfg.type, host: cfg.host, port: cfg.port, enabled: cfg.enabled },
      egressIP,
      location,
      endpoints: [
        {
          name: "出口 IP 检测",
          url: "https://www.cloudflare.com/cdn-cgi/trace",
          ok: egressIP !== "未知",
          httpCode: ipCode,
          latencyMs: ipMs,
          detail: egressIP !== "未知" ? `${egressIP}${location ? ` · ${location}` : ""}` : ipDetail,
        },
        {
          name: "Google OAuth",
          url: "https://oauth2.googleapis.com",
          ok: oauth.code > 0 && oauth.code < 500,
          httpCode: oauth.code,
          latencyMs: oauth.ms,
          detail: oauth.detail,
        },
        {
          name: "Gemini API",
          url: "https://generativelanguage.googleapis.com",
          ok: gemini.code > 0 && gemini.code < 500,
          httpCode: gemini.code,
          latencyMs: gemini.ms,
          detail: gemini.detail,
        },
      ],
    };
  }

  async readLogs(limit = 120) {
    try {
      const st = await fs.stat(LOG_PATH);
      const readSize = Math.min(st.size, 256 * 1024);
      const fh = await fs.open(LOG_PATH, "r");
      try {
        const buf = Buffer.alloc(readSize);
        await fh.read(buf, 0, readSize, Math.max(0, st.size - readSize));
        const text = buf.toString("utf8");
        const parsed = [];
        for (const line of text.split("\n")) {
          const t = line.trim();
          if (!t.startsWith("{")) continue;
          try {
            parsed.push(JSON.parse(t));
          } catch {}
        }
        return parsed.slice(-limit).reverse();
      } finally {
        await fh.close();
      }
    } catch {
      return [];
    }
  }

  async clearLogs() {
    await fs.mkdir(SUPPORT_DIR, { recursive: true });
    await fs.writeFile(LOG_PATH, "", "utf8");
    return { ok: true };
  }

  async getRuntimeStatus() {
    let sourceVersion = "未检测";
    let runtimeVersion = "未生成";
    let runtimeExists = false;
    let isProxiedProcess = false;
    let originalRunning = false;
    let proxiedRunning = false;

    try {
      const { stdout } = await execFileAsync("/usr/bin/plutil", [
        "-convert",
        "json",
        "-o",
        "-",
        path.join(SOURCE_APP_PATH, "Contents", "Info.plist"),
      ]);
      const info = JSON.parse(stdout);
      sourceVersion = `${info.CFBundleShortVersionString || "?"} (${info.CFBundleVersion || "?"})`;
    } catch {}

    try {
      await fs.access(RUNTIME_APP_PATH);
      runtimeExists = true;
      const stampRaw = await fs.readFile(VERSION_STAMP_PATH, "utf8");
      const stamp = JSON.parse(stampRaw);
      runtimeVersion = `${stamp.shortVersion || "?"} (${stamp.buildVersion || "?"})`;
    } catch {}

    try {
      const { stdout } = await execFileAsync("/usr/bin/pgrep", ["-fl", "Antigravity"]);
      for (const line of stdout.split("\n")) {
        if (line.includes("/Applications/Antigravity.app/Contents/MacOS/Antigravity")) {
          originalRunning = true;
        }
        if (line.includes(path.join(RUNTIME_APP_PATH, "Contents", "MacOS", "Antigravity"))) {
          proxiedRunning = true;
        }
      }
    } catch {}

    isProxiedProcess = proxiedRunning;

    let launcherInstalled = false;
    try {
      await fs.access(INSTALLER_APP_CLI);
      launcherInstalled = true;
    } catch {}

    return {
      sourceVersion,
      runtimeVersion,
      runtimeExists,
      originalRunning,
      proxiedRunning,
      isProxiedProcess,
      launcherInstalled,
      configPath: CONFIG_PATH,
      logPath: LOG_PATH,
    };
  }

  async syncRuntime() {
    try {
      await fs.access(INSTALLER_APP_CLI);
    } catch {
      return {
        ok: false,
        output: "未在 /Applications/AntigravityProxy.app 找到启动器，请先运行 make install。",
      };
    }
    try {
      const { stdout, stderr } = await execFileAsync(INSTALLER_APP_CLI, ["--sync-only"], {
        timeout: 120000,
      });
      return {
        ok: true,
        output: [stdout, stderr].filter(Boolean).join("\n").trim(),
      };
    } catch (err) {
      return {
        ok: false,
        output: [err.stdout, err.stderr, err.message].filter(Boolean).join("\n").trim(),
      };
    }
  }
}
