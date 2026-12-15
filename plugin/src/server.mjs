import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import { UsageReader } from "./usage_reader.mjs";
import { ProxyService } from "./proxy_service.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = path.resolve(__dirname, "..");
const DASHBOARD_HTML_PATH =
  process.env.AGPROXY_APP_HTML || path.join(PLUGIN_ROOT, "dist", "dashboard.html");
const DASHBOARD_URI = "ui://antigravity-proxy/dashboard.html";
const MCP_APP_MIME = "text/html;profile=mcp-app";

const usageReader = new UsageReader();
const proxyService = new ProxyService();

const server = new McpServer(
  {
    name: "antigravity-proxy",
    version: "1.0.0",
  },
  {
    capabilities: {
      tools: {},
      resources: {},
    },
  }
);

async function buildSnapshot({ range = "current", conversationId = "", initialTab = "usage" } = {}) {
  const [usage, config, logs, runtime] = await Promise.all([
    usageReader.getSnapshot({ range, conversationId }),
    proxyService.readConfig(),
    proxyService.readLogs(120),
    proxyService.getRuntimeStatus(),
  ]);
  return {
    initialTab,
    usage,
    proxy: {
      config,
      logs,
      runtime,
    },
  };
}

function fmtPct(rate) {
  return `${(Number(rate || 0) * 100).toFixed(1)}%`;
}

// 1. Register single-file HTML MCP App UI resource
server.registerResource(
  "View Usage & Proxy Dashboard",
  DASHBOARD_URI,
  {
    description: "Real-time Token & Prompt Cache usage monitor and macOS non-TUN proxy panel.",
    mimeType: MCP_APP_MIME,
    _meta: {
      ui: {
        prefersBorder: false,
      },
    },
  },
  async (uri) => {
    const html = await fs.readFile(DASHBOARD_HTML_PATH, "utf8");
    return {
      contents: [
        {
          uri: uri.href,
          mimeType: MCP_APP_MIME,
          text: html,
          _meta: {
            ui: {
              prefersBorder: false,
            },
          },
        },
      ],
    };
  }
);

// 2. Main entrypoint tool (side pane "+" menu, left sidebar full-page, and model-callable)
server.registerTool(
  "view_usage",
  {
    title: "View Usage",
    description:
      "Open the embedded View Usage & Proxy panel inside Antigravity to display real-time input tokens, prompt cache hits (cache_read_tokens), cache hit rate, output tokens, and macOS non-TUN proxy controls.",
    inputSchema: {
      tab: z
        .enum(["usage", "proxy"])
        .optional()
        .describe("Initial tab to display: 'usage' (default) or 'proxy'."),
      range: z
        .enum(["current", "today", "7d", "all"])
        .optional()
        .describe("Token aggregation range: 'current' (default), 'today', '7d', or 'all'."),
    },
    _meta: {
      ui: {
        resourceUri: DASHBOARD_URI,
      },
      "com.google.antigravity/ui": {
        entrypoints: [
          {
            type: "aux_pane",
            title: "View Usage",
          },
          {
            type: "global",
            title: "View Usage & Proxy",
          },
        ],
      },
    },
  },
  async (args) => {
    const tab = args?.tab === "proxy" ? "proxy" : "usage";
    const range = ["current", "today", "7d", "all"].includes(args?.range) ? args.range : "current";
    const snapshot = await buildSnapshot({ range, initialTab: tab });
    const t = snapshot.usage.totals;
    const activeTitle = snapshot.usage.activeConversation?.title || "暂无会话";
    const cfg = snapshot.proxy.config;

    return {
      content: [
        {
          type: "text",
          text:
            `View Usage (${range}) — 活跃会话「${activeTitle}」: ` +
            `总输入 ${t.totalInput.toLocaleString()} (新增 ${t.uncachedInput.toLocaleString()}, 命中缓存 ${t.cacheRead.toLocaleString()}, 命中率 ${fmtPct(t.cacheHitRate)}), ` +
            `输出 ${t.output.toLocaleString()} (${t.stepCount} 步) | ` +
            `代理 ${cfg.type.toUpperCase()} ${cfg.host}:${cfg.port} (${cfg.enabled ? "启用" : "暂停"})`,
        },
      ],
      structuredContent: snapshot,
    };
  }
);

// 3. App-only tools called directly by the embedded UI
server.registerTool(
  "get_snapshot",
  {
    title: "Get Usage & Proxy Snapshot",
    description: "App-only live refresh snapshot for View Usage & Proxy dashboard.",
    inputSchema: {
      range: z.enum(["current", "today", "7d", "all"]).optional(),
      conversationId: z.string().optional(),
    },
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
  async (args) => {
    const range = ["current", "today", "7d", "all"].includes(args?.range) ? args.range : "current";
    const conversationId = typeof args?.conversationId === "string" ? args.conversationId : "";
    const snapshot = await buildSnapshot({ range, conversationId });
    return {
      content: [{ type: "text", text: "ok" }],
      structuredContent: snapshot,
    };
  }
);

server.registerTool(
  "scan_ports",
  {
    title: "Scan Local Proxy Ports",
    description: "App-only tool to scan common local proxy ports on macOS.",
    inputSchema: {
      host: z.string().optional(),
    },
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
  async (args) => {
    const ports = await proxyService.scanPorts(args?.host);
    return {
      content: [{ type: "text", text: `scanned ${ports.length} ports` }],
      structuredContent: { ports },
    };
  }
);

server.registerTool(
  "check_connectivity",
  {
    title: "Check Proxy Connectivity",
    description: "App-only tool to test egress IP, Google OAuth, and Gemini API via proxy.",
    inputSchema: {
      enabled: z.boolean().optional(),
      type: z.enum(["socks5", "http"]).optional(),
      host: z.string().optional(),
      port: z.number().optional(),
      username: z.string().optional(),
      password: z.string().optional(),
    },
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
  async (args) => {
    const current = await proxyService.readConfig();
    const override = {
      ...current,
      ...(args?.enabled !== undefined ? { enabled: args.enabled } : {}),
      ...(args?.type ? { type: args.type } : {}),
      ...(args?.host ? { host: args.host } : {}),
      ...(args?.port ? { port: args.port } : {}),
      ...(args?.username !== undefined ? { username: args.username } : {}),
      ...(args?.password !== undefined ? { password: args.password } : {}),
    };
    const result = await proxyService.checkConnectivity(override);
    return {
      content: [{ type: "text", text: `egress=${result.egressIP}` }],
      structuredContent: result,
    };
  }
);

server.registerTool(
  "save_proxy_config",
  {
    title: "Save Proxy Config",
    description: "App-only tool to save ~/Library/Application Support/AntigravityProxy/config.json.",
    inputSchema: {
      enabled: z.boolean().optional(),
      type: z.enum(["socks5", "http"]).optional(),
      host: z.string().optional(),
      port: z.number().optional(),
      username: z.string().optional(),
      password: z.string().optional(),
      fakeIpEnabled: z.boolean().optional(),
      timeoutMs: z.number().optional(),
      bypassDomains: z.union([z.array(z.string()), z.string()]).optional(),
    },
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
  async (args) => {
    const config = await proxyService.saveConfig(args || {});
    return {
      content: [{ type: "text", text: "saved" }],
      structuredContent: { config },
    };
  }
);

server.registerTool(
  "clear_proxy_logs",
  {
    title: "Clear Proxy Logs",
    description: "App-only tool to truncate proxy.log.",
    inputSchema: {},
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
  async () => {
    const res = await proxyService.clearLogs();
    return {
      content: [{ type: "text", text: "cleared" }],
      structuredContent: res,
    };
  }
);

server.registerTool(
  "sync_runtime",
  {
    title: "Sync Runtime App",
    description: "App-only tool to sync and re-sign Runtime Antigravity.app via AntigravityProxy --sync-only.",
    inputSchema: {},
    _meta: {
      ui: {
        visibility: ["app"],
      },
    },
  },
  async () => {
    const res = await proxyService.syncRuntime();
    const runtime = await proxyService.getRuntimeStatus();
    return {
      content: [{ type: "text", text: res.ok ? "sync ok" : "sync failed" }],
      structuredContent: { ...res, runtime },
    };
  }
);

const transport = new StdioServerTransport();
await server.connect(transport);
