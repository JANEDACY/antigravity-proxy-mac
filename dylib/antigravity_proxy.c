#define _DARWIN_C_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

/* ============================================================================
 * DYLD Interpose Macro
 * ============================================================================ */
#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _interpose_##_replacee \
    __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&_replacement, \
        (const void *)(unsigned long)&_replacee \
    };

/* ============================================================================
 * Constants & Configuration
 * ============================================================================ */
#define MAX_HOST_LEN 256
#define MAX_STR_LEN  256
#define MAX_BYPASS   32
#define FAKEIP_SLOTS 4096
#define FAKEIP_MAGIC 0x41475058U /* 'AGPX' */
#define FAKEIP_VER   1U
#define MAX_LOG_SIZE (2 * 1024 * 1024)
#define PTR_HASH_CAP 2048

typedef enum {
    PROXY_SOCKS5 = 0,
    PROXY_HTTP   = 1
} proxy_type_t;

typedef struct {
    int enabled;
    proxy_type_t type;
    char host[MAX_HOST_LEN];
    uint16_t port;
    char username[MAX_STR_LEN];
    char password[MAX_STR_LEN];
    int fake_ip_enabled;
    int timeout_ms;
    char bypass_domains[MAX_BYPASS][MAX_HOST_LEN];
    int bypass_count;
} proxy_config_t;

/* Cross-process shared FakeIP table */
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t next_slot;
    uint32_t reserved;
    struct {
        uint64_t last_used_ms;
        char domain[MAX_HOST_LEN];
    } entries[FAKEIP_SLOTS];
} fakeip_shm_t;

/* Synthetic addrinfo allocation */
typedef struct {
    struct addrinfo ai;
    struct sockaddr_in sin;
} fake_addrinfo_t;

static pthread_mutex_t g_cfg_lock = PTHREAD_MUTEX_INITIALIZER;
static proxy_config_t g_cfg = {
    .enabled = 1,
    .type = PROXY_SOCKS5,
    .host = "127.0.0.1",
    .port = 7890,
    .username = "",
    .password = "",
    .fake_ip_enabled = 1,
    .timeout_ms = 8000,
    .bypass_count = 0
};
static time_t g_last_cfg_check = 0;
static time_t g_last_cfg_mtime = -1;
static int g_cfg_initialized = 0;

static pthread_mutex_t g_shm_lock = PTHREAD_MUTEX_INITIALIZER;
static fakeip_shm_t *g_shm = NULL;
static int g_shm_lock_fd = -1;

static pthread_mutex_t g_ptr_lock = PTHREAD_MUTEX_INITIALIZER;
static struct addrinfo *g_our_ptrs[PTR_HASH_CAP];

static pthread_mutex_t g_log_lock = PTHREAD_MUTEX_INITIALIZER;

static _Thread_local int g_in_hook = 0;

/* ============================================================================
 * Utilities: Time, Paths, String, Base64
 * ============================================================================ */
static uint64_t now_ms_monotonic(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static uint64_t now_ms_wall(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void get_support_dir(char *out, size_t cap) {
    const char *home = getenv("HOME");
    if (!home || !*home) home = "/tmp";
    snprintf(out, cap, "%s/Library/Application Support/AntigravityProxy", home);
}

static void get_config_path(char *out, size_t cap) {
    const char *env = getenv("AGPROXY_CONFIG_PATH");
    if (env && *env) {
        snprintf(out, cap, "%s", env);
        return;
    }
    char dir[512];
    get_support_dir(dir, sizeof(dir));
    snprintf(out, cap, "%s/config.json", dir);
}

static void get_log_path(char *out, size_t cap) {
    const char *env = getenv("AGPROXY_LOG_PATH");
    if (env && *env) {
        snprintf(out, cap, "%s", env);
        return;
    }
    char dir[512];
    get_support_dir(dir, sizeof(dir));
    snprintf(out, cap, "%s/proxy.log", dir);
}

static void get_fakeip_path(char *out, size_t cap) {
    const char *env = getenv("AGPROXY_FAKEIP_PATH");
    if (env && *env) {
        snprintf(out, cap, "%s", env);
        return;
    }
    char dir[512];
    get_support_dir(dir, sizeof(dir));
    snprintf(out, cap, "%s/fakeip.shm", dir);
}

static void ensure_parent_dir(const char *filepath) {
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", filepath);
    char *slash = strrchr(tmp, '/');
    if (!slash || slash == tmp) return;
    *slash = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

static int ascii_strcasecmp_n(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'Z') ca += 32;
        if (cb >= 'A' && cb <= 'Z') cb += 32;
        if (ca != cb) return (int)ca - (int)cb;
        if (ca == 0) return 0;
    }
    return 0;
}

static int ends_with_ci(const char *s, const char *suffix) {
    size_t sl = strlen(s);
    size_t sufl = strlen(suffix);
    if (sl < sufl) return 0;
    return ascii_strcasecmp_n(s + sl - sufl, suffix, sufl) == 0;
}

static size_t base64_encode(const uint8_t *in, size_t len, char *out, size_t out_cap) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t j = 0;
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = ((uint32_t)in[i]) << 16;
        if (i + 1 < len) v |= ((uint32_t)in[i + 1]) << 8;
        if (i + 2 < len) v |= (uint32_t)in[i + 2];
        if (j + 4 >= out_cap) break;
        out[j++] = tbl[(v >> 18) & 0x3F];
        out[j++] = tbl[(v >> 12) & 0x3F];
        out[j++] = (i + 1 < len) ? tbl[(v >> 6) & 0x3F] : '=';
        out[j++] = (i + 2 < len) ? tbl[v & 0x3F] : '=';
    }
    out[j] = '\0';
    return j;
}

/* ============================================================================
 * Minimal Safe JSON Parser for Config
 * ============================================================================ */
static const char *skip_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    return p;
}

static const char *find_json_key(const char *json, const char *key) {
    char pat[128];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    size_t pat_len = strlen(pat);
    const char *p = json;
    int in_str = 0;
    int depth = 0;
    while (*p) {
        if (*p == '"' && (p == json || p[-1] != '\\')) {
            if (!in_str && depth == 1 && strncmp(p, pat, pat_len) == 0) {
                const char *after = skip_ws(p + pat_len);
                if (*after == ':') {
                    return skip_ws(after + 1);
                }
            }
            in_str = !in_str;
        } else if (!in_str) {
            if (*p == '{') depth++;
            else if (*p == '}') depth--;
        }
        p++;
    }
    return NULL;
}

static int parse_json_bool(const char *json, const char *key, int *out) {
    const char *v = find_json_key(json, key);
    if (!v) return 0;
    if (strncmp(v, "true", 4) == 0) { *out = 1; return 1; }
    if (strncmp(v, "false", 5) == 0) { *out = 0; return 1; }
    return 0;
}

static int parse_json_int(const char *json, const char *key, int *out) {
    const char *v = find_json_key(json, key);
    if (!v) return 0;
    char *end = NULL;
    long val = strtol(v, &end, 10);
    if (end == v) return 0;
    *out = (int)val;
    return 1;
}

static int parse_json_str(const char *json, const char *key, char *out, size_t cap) {
    const char *v = find_json_key(json, key);
    if (!v || *v != '"') return 0;
    v++;
    size_t i = 0;
    while (*v && *v != '"' && i + 1 < cap) {
        if (*v == '\\' && v[1]) {
            v++;
        }
        out[i++] = *v++;
    }
    out[i] = '\0';
    return 1;
}

static void add_bypass_domain(proxy_config_t *cfg, const char *dom) {
    while (*dom == ' ' || *dom == '\t') dom++;
    if (!*dom || cfg->bypass_count >= MAX_BYPASS) return;
    snprintf(cfg->bypass_domains[cfg->bypass_count], MAX_HOST_LEN, "%s", dom);
    size_t len = strlen(cfg->bypass_domains[cfg->bypass_count]);
    while (len > 0 && (cfg->bypass_domains[cfg->bypass_count][len - 1] == ' ' ||
                       cfg->bypass_domains[cfg->bypass_count][len - 1] == '\t')) {
        cfg->bypass_domains[cfg->bypass_count][--len] = '\0';
    }
    if (len > 0) cfg->bypass_count++;
}

static void parse_bypass_list(const char *json, proxy_config_t *cfg) {
    const char *v = find_json_key(json, "bypassDomains");
    if (!v) return;
    cfg->bypass_count = 0;
    if (*v == '[') {
        v++;
        while (*v && *v != ']') {
            v = skip_ws(v);
            if (*v == '"') {
                v++;
                char buf[MAX_HOST_LEN];
                size_t i = 0;
                while (*v && *v != '"' && i + 1 < sizeof(buf)) {
                    if (*v == '\\' && v[1]) v++;
                    buf[i++] = *v++;
                }
                buf[i] = '\0';
                if (*v == '"') v++;
                add_bypass_domain(cfg, buf);
            } else {
                v++;
            }
        }
    } else if (*v == '"') {
        v++;
        char buf[1024];
        size_t i = 0;
        while (*v && *v != '"' && i + 1 < sizeof(buf)) buf[i++] = *v++;
        buf[i] = '\0';
        char *tok = buf;
        char *comma = NULL;
        while ((comma = strchr(tok, ',')) != NULL) {
            *comma = '\0';
            add_bypass_domain(cfg, tok);
            tok = comma + 1;
        }
        add_bypass_domain(cfg, tok);
    }
}

static void apply_env_overrides(proxy_config_t *cfg) {
    const char *v;
    if ((v = getenv("AGPROXY_ENABLED")) != NULL && *v) {
        cfg->enabled = (strcmp(v, "0") != 0 && ascii_strcasecmp_n(v, "false", 5) != 0);
    }
    if ((v = getenv("AGPROXY_TYPE")) != NULL && *v) {
        cfg->type = (ascii_strcasecmp_n(v, "http", 4) == 0) ? PROXY_HTTP : PROXY_SOCKS5;
    }
    if ((v = getenv("AGPROXY_HOST")) != NULL && *v) {
        snprintf(cfg->host, sizeof(cfg->host), "%s", v);
    }
    if ((v = getenv("AGPROXY_PORT")) != NULL && *v) {
        int p = atoi(v);
        if (p > 0 && p <= 65535) cfg->port = (uint16_t)p;
    }
    if ((v = getenv("AGPROXY_USER")) != NULL) {
        snprintf(cfg->username, sizeof(cfg->username), "%s", v);
    }
    if ((v = getenv("AGPROXY_PASS")) != NULL) {
        snprintf(cfg->password, sizeof(cfg->password), "%s", v);
    }
    if ((v = getenv("AGPROXY_FAKEIP")) != NULL && *v) {
        cfg->fake_ip_enabled = (strcmp(v, "0") != 0 && ascii_strcasecmp_n(v, "false", 5) != 0);
    }
    if ((v = getenv("AGPROXY_TIMEOUT_MS")) != NULL && *v) {
        int t = atoi(v);
        if (t >= 500 && t <= 60000) cfg->timeout_ms = t;
    }
    if ((v = getenv("AGPROXY_BYPASS")) != NULL && *v) {
        cfg->bypass_count = 0;
        char buf[1024];
        snprintf(buf, sizeof(buf), "%s", v);
        char *tok = buf;
        char *comma = NULL;
        while ((comma = strchr(tok, ',')) != NULL) {
            *comma = '\0';
            add_bypass_domain(cfg, tok);
            tok = comma + 1;
        }
        add_bypass_domain(cfg, tok);
    }
}

static void load_config_locked(void) {
    char path[1024];
    get_config_path(path, sizeof(path));

    time_t now = time(NULL);
    if (g_cfg_initialized && (now - g_last_cfg_check) < 1) {
        return;
    }
    g_last_cfg_check = now;

    struct stat st;
    if (stat(path, &st) == 0) {
        if (!g_cfg_initialized || st.st_mtime != g_last_cfg_mtime) {
            g_last_cfg_mtime = st.st_mtime;
            int fd = open(path, O_RDONLY);
            if (fd >= 0) {
                char buf[16384];
                ssize_t n = read(fd, buf, sizeof(buf) - 1);
                close(fd);
                if (n > 0) {
                    buf[n] = '\0';
                    proxy_config_t next;
                    memset(&next, 0, sizeof(next));
                    next.enabled = 1;
                    next.type = PROXY_SOCKS5;
                    snprintf(next.host, sizeof(next.host), "127.0.0.1");
                    next.port = 7890;
                    next.fake_ip_enabled = 1;
                    next.timeout_ms = 8000;

                    parse_json_bool(buf, "enabled", &next.enabled);
                    char type_str[32] = {0};
                    if (parse_json_str(buf, "type", type_str, sizeof(type_str))) {
                        next.type = (ascii_strcasecmp_n(type_str, "http", 4) == 0)
                                        ? PROXY_HTTP : PROXY_SOCKS5;
                    }
                    parse_json_str(buf, "host", next.host, sizeof(next.host));
                    int p = 7890;
                    if (parse_json_int(buf, "port", &p) && p > 0 && p <= 65535) {
                        next.port = (uint16_t)p;
                    }
                    parse_json_str(buf, "username", next.username, sizeof(next.username));
                    parse_json_str(buf, "password", next.password, sizeof(next.password));
                    parse_json_bool(buf, "fakeIpEnabled", &next.fake_ip_enabled);
                    int t = 8000;
                    if (parse_json_int(buf, "timeoutMs", &t) && t >= 500 && t <= 60000) {
                        next.timeout_ms = t;
                    }
                    parse_bypass_list(buf, &next);
                    g_cfg = next;
                }
            }
        }
    }
    apply_env_overrides(&g_cfg);
    g_cfg_initialized = 1;
}

static void get_config(proxy_config_t *out) {
    pthread_mutex_lock(&g_cfg_lock);
    load_config_locked();
    *out = g_cfg;
    pthread_mutex_unlock(&g_cfg_lock);
}

/* ============================================================================
 * JSONL Logging
 * ============================================================================ */
static void json_escape(const char *in, char *out, size_t cap) {
    size_t j = 0;
    for (size_t i = 0; in && in[i] && j + 2 < cap; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '"' || c == '\\') {
            if (j + 2 >= cap) break;
            out[j++] = '\\';
            out[j++] = (char)c;
        } else if (c < 0x20) {
            out[j++] = ' ';
        } else {
            out[j++] = (char)c;
        }
    }
    out[j] = '\0';
}

static void write_log(const char *proto, const char *action, const char *target,
                      uint64_t ms, int ok, const char *err_msg) {
    char path[1024];
    get_log_path(path, sizeof(path));

    const char *proc = getprogname();
    if (!proc) proc = "unknown";

    char target_esc[320], proc_esc[128], err_esc[256];
    json_escape(target ? target : "", target_esc, sizeof(target_esc));
    json_escape(proc, proc_esc, sizeof(proc_esc));
    json_escape(err_msg ? err_msg : "", err_esc, sizeof(err_esc));

    time_t t = time(NULL);
    struct tm tm_now;
    localtime_r(&t, &tm_now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%S", &tm_now);

    char line[1024];
    int len;
    if (err_msg && *err_msg) {
        len = snprintf(line, sizeof(line),
            "{\"ts\":\"%s\",\"pid\":%d,\"proc\":\"%s\",\"proto\":\"%s\","
            "\"action\":\"%s\",\"target\":\"%s\",\"ms\":%llu,\"ok\":%s,\"err\":\"%s\"}\n",
            ts, (int)getpid(), proc_esc, proto, action, target_esc,
            (unsigned long long)ms, ok ? "true" : "false", err_esc);
    } else {
        len = snprintf(line, sizeof(line),
            "{\"ts\":\"%s\",\"pid\":%d,\"proc\":\"%s\",\"proto\":\"%s\","
            "\"action\":\"%s\",\"target\":\"%s\",\"ms\":%llu,\"ok\":%s}\n",
            ts, (int)getpid(), proc_esc, proto, action, target_esc,
            (unsigned long long)ms, ok ? "true" : "false");
    }
    if (len <= 0 || len >= (int)sizeof(line)) return;

    pthread_mutex_lock(&g_log_lock);
    ensure_parent_dir(path);
    struct stat st;
    int flags = O_WRONLY | O_CREAT | O_APPEND;
    if (stat(path, &st) == 0 && st.st_size > MAX_LOG_SIZE) {
        flags = O_WRONLY | O_CREAT | O_TRUNC;
    }
    int fd = open(path, flags, 0644);
    if (fd >= 0) {
        ssize_t w = write(fd, line, (size_t)len);
        (void)w;
        close(fd);
    }
    pthread_mutex_unlock(&g_log_lock);
}

/* ============================================================================
 * Cross-Process Shared FakeIP Table (198.18.0.0/15)
 * ============================================================================ */
static fakeip_shm_t *ensure_fakeip_shm(void) {
    if (g_shm) return g_shm;

    char path[1024];
    get_fakeip_path(path, sizeof(path));
    ensure_parent_dir(path);

    int fd = open(path, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        snprintf(path, sizeof(path), "/tmp/agproxy_fakeip_%u.shm", (unsigned)getuid());
        fd = open(path, O_RDWR | O_CREAT, 0644);
        if (fd < 0) return NULL;
    }

    char lock_path[1040];
    snprintf(lock_path, sizeof(lock_path), "%s.lock", path);
    g_shm_lock_fd = open(lock_path, O_RDWR | O_CREAT, 0644);
    if (g_shm_lock_fd >= 0) flock(g_shm_lock_fd, LOCK_EX);

    struct stat st;
    if (fstat(fd, &st) == 0 && (size_t)st.st_size < sizeof(fakeip_shm_t)) {
        if (ftruncate(fd, (off_t)sizeof(fakeip_shm_t)) != 0) {
            if (g_shm_lock_fd >= 0) flock(g_shm_lock_fd, LOCK_UN);
            close(fd);
            return NULL;
        }
    }

    void *mem = mmap(NULL, sizeof(fakeip_shm_t), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (mem == MAP_FAILED) {
        if (g_shm_lock_fd >= 0) flock(g_shm_lock_fd, LOCK_UN);
        return NULL;
    }

    fakeip_shm_t *shm = (fakeip_shm_t *)mem;
    if (shm->magic != FAKEIP_MAGIC || shm->version != FAKEIP_VER) {
        memset(shm, 0, sizeof(*shm));
        shm->magic = FAKEIP_MAGIC;
        shm->version = FAKEIP_VER;
        shm->next_slot = 1;
    }
    if (g_shm_lock_fd >= 0) flock(g_shm_lock_fd, LOCK_UN);

    g_shm = shm;
    return g_shm;
}

static uint32_t fakeip_alloc_or_get(const char *domain) {
    pthread_mutex_lock(&g_shm_lock);
    fakeip_shm_t *shm = ensure_fakeip_shm();
    if (!shm) {
        pthread_mutex_unlock(&g_shm_lock);
        return 0;
    }

    if (g_shm_lock_fd >= 0) flock(g_shm_lock_fd, LOCK_EX);

    uint64_t now = now_ms_wall();
    uint32_t found = 0;
    for (uint32_t i = 1; i < FAKEIP_SLOTS; i++) {
        if (shm->entries[i].domain[0] &&
            strncmp(shm->entries[i].domain, domain, MAX_HOST_LEN) == 0) {
            shm->entries[i].last_used_ms = now;
            found = i;
            break;
        }
    }

    if (!found) {
        uint32_t slot = shm->next_slot;
        if (slot == 0 || slot >= FAKEIP_SLOTS) slot = 1;
        shm->next_slot = (slot + 1 >= FAKEIP_SLOTS) ? 1 : (slot + 1);
        snprintf(shm->entries[slot].domain, MAX_HOST_LEN, "%s", domain);
        shm->entries[slot].last_used_ms = now;
        found = slot;
    }

    if (g_shm_lock_fd >= 0) flock(g_shm_lock_fd, LOCK_UN);
    pthread_mutex_unlock(&g_shm_lock);

    /* 198.18.<hi>.<lo> in host byte order */
    return (198U << 24) | (18U << 16) | ((found >> 8) << 8) | (found & 0xFFU);
}

static int fakeip_lookup(uint32_t host_ipv4, char *out, size_t cap) {
    /* 198.18.0.0/15 => top 15 bits match 198.18.0.0 */
    if ((host_ipv4 & 0xFFFE0000U) != 0xC6120000U) return 0;
    uint32_t slot = host_ipv4 & 0x0FFFU;
    if (slot == 0 || slot >= FAKEIP_SLOTS) return 0;

    pthread_mutex_lock(&g_shm_lock);
    fakeip_shm_t *shm = ensure_fakeip_shm();
    int ok = 0;
    if (shm && shm->entries[slot].domain[0]) {
        snprintf(out, cap, "%s", shm->entries[slot].domain);
        ok = 1;
    }
    pthread_mutex_unlock(&g_shm_lock);
    return ok;
}

/* ============================================================================
 * Synthetic addrinfo Tracking Table
 * ============================================================================ */
static void track_our_ptr(struct addrinfo *p) {
    pthread_mutex_lock(&g_ptr_lock);
    uintptr_t h = ((uintptr_t)p >> 4) % PTR_HASH_CAP;
    for (size_t i = 0; i < PTR_HASH_CAP; i++) {
        size_t idx = (h + i) % PTR_HASH_CAP;
        if (g_our_ptrs[idx] == NULL) {
            g_our_ptrs[idx] = p;
            break;
        }
    }
    pthread_mutex_unlock(&g_ptr_lock);
}

static int untrack_our_ptr(struct addrinfo *p) {
    int found = 0;
    pthread_mutex_lock(&g_ptr_lock);
    uintptr_t h = ((uintptr_t)p >> 4) % PTR_HASH_CAP;
    for (size_t i = 0; i < PTR_HASH_CAP; i++) {
        size_t idx = (h + i) % PTR_HASH_CAP;
        if (g_our_ptrs[idx] == p) {
            g_our_ptrs[idx] = NULL;
            found = 1;
            break;
        }
    }
    pthread_mutex_unlock(&g_ptr_lock);
    return found;
}

/* ============================================================================
 * Address & Domain Bypass Classification
 * ============================================================================ */
static int is_ip_literal(const char *node) {
    struct in_addr a4;
    struct in6_addr a6;
    if (inet_pton(AF_INET, node, &a4) == 1) return 1;
    if (inet_pton(AF_INET6, node, &a6) == 1) return 1;
    return 0;
}

static int is_bypassed_domain(const char *node, const proxy_config_t *cfg) {
    if (!node || !*node) return 1;
    if (ascii_strcasecmp_n(node, "localhost", 10) == 0) return 1;
    if (ends_with_ci(node, ".localhost") ||
        ends_with_ci(node, ".local") ||
        ends_with_ci(node, ".internal")) {
        return 1;
    }
    for (int i = 0; i < cfg->bypass_count; i++) {
        const char *pat = cfg->bypass_domains[i];
        if (!*pat) continue;
        if (pat[0] == '.' && ends_with_ci(node, pat)) return 1;
        if (ascii_strcasecmp_n(node, pat, MAX_HOST_LEN) == 0) return 1;
        char dot_pat[MAX_HOST_LEN + 2];
        snprintf(dot_pat, sizeof(dot_pat), ".%s", pat);
        if (ends_with_ci(node, dot_pat)) return 1;
    }
    return 0;
}

static int is_bypassed_ipv4(uint32_t h_ip) {
    uint8_t a = (uint8_t)(h_ip >> 24);
    uint8_t b = (uint8_t)((h_ip >> 16) & 0xFF);
    if (a == 0) return 1;                              /* 0.0.0.0/8 */
    if (a == 127) return 1;                            /* 127.0.0.0/8 */
    if (a == 10) return 1;                             /* 10.0.0.0/8 */
    if (a == 172 && b >= 16 && b <= 31) return 1;      /* 172.16.0.0/12 */
    if (a == 192 && b == 168) return 1;                /* 192.168.0.0/16 */
    if (a == 169 && b == 254) return 1;                /* 169.254.0.0/16 */
    return 0;
}

static int is_v4_mapped_v6(const struct in6_addr *a6, uint32_t *out_host_v4) {
    static const uint8_t prefix[12] = {0,0,0,0, 0,0,0,0, 0,0,0xFF,0xFF};
    if (memcmp(a6->s6_addr, prefix, 12) == 0) {
        uint32_t net_v4;
        memcpy(&net_v4, a6->s6_addr + 12, 4);
        *out_host_v4 = ntohl(net_v4);
        return 1;
    }
    return 0;
}

static int is_bypassed_ipv6(const struct in6_addr *a6) {
    uint32_t v4;
    if (is_v4_mapped_v6(a6, &v4)) {
        return is_bypassed_ipv4(v4);
    }
    /* :: */
    int all_zero = 1;
    for (int i = 0; i < 16; i++) {
        if (a6->s6_addr[i] != 0) { all_zero = 0; break; }
    }
    if (all_zero) return 1;
    /* ::1 */
    int is_loop = 1;
    for (int i = 0; i < 15; i++) {
        if (a6->s6_addr[i] != 0) { is_loop = 0; break; }
    }
    if (is_loop && a6->s6_addr[15] == 1) return 1;
    /* fc00::/7 */
    if ((a6->s6_addr[0] & 0xFE) == 0xFC) return 1;
    /* fe80::/10 */
    if (a6->s6_addr[0] == 0xFE && (a6->s6_addr[1] & 0xC0) == 0x80) return 1;
    return 0;
}

/* ============================================================================
 * Non-blocking Poll-Driven I/O Helpers
 * ============================================================================ */
static int remaining_ms(uint64_t deadline) {
    uint64_t now = now_ms_monotonic();
    if (now >= deadline) return 0;
    uint64_t diff = deadline - now;
    return (diff > 60000ULL) ? 60000 : (int)diff;
}

static int wait_fd(int fd, short events, uint64_t deadline) {
    while (1) {
        int rem = remaining_ms(deadline);
        if (rem <= 0) {
            errno = ETIMEDOUT;
            return -1;
        }
        struct pollfd pfd = { .fd = fd, .events = events, .revents = 0 };
        int rc = poll(&pfd, 1, rem);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (rc == 0) {
            errno = ETIMEDOUT;
            return -1;
        }
        if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
            int err = 0;
            socklen_t elen = sizeof(err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) == 0 && err != 0) {
                errno = err;
            } else if (!(pfd.revents & events)) {
                errno = ECONNRESET;
            }
            if (!(pfd.revents & events)) return -1;
        }
        return 0;
    }
}

static int send_all(int fd, const void *buf, size_t len, uint64_t deadline) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (wait_fd(fd, POLLOUT, deadline) != 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static int recv_all(int fd, void *buf, size_t len, uint64_t deadline) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n > 0) {
            got += (size_t)n;
            continue;
        }
        if (n == 0) {
            errno = ECONNRESET;
            return -1;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (wait_fd(fd, POLLIN, deadline) != 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static int connect_with_timeout(int fd, const struct sockaddr *sa, socklen_t slen, uint64_t deadline) {
    int rc = connect(fd, sa, slen);
    if (rc == 0) return 0;
    if (errno != EINPROGRESS && errno != EALREADY) return -1;
    if (wait_fd(fd, POLLOUT, deadline) != 0) return -1;
    int err = 0;
    socklen_t elen = sizeof(err);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0) return -1;
    if (err != 0) {
        errno = err;
        return -1;
    }
    return 0;
}

/* ============================================================================
 * SOCKS5 & HTTP CONNECT Handshakes
 * ============================================================================ */
typedef struct {
    int is_domain;
    char domain[MAX_HOST_LEN];
    int is_ipv6;
    uint8_t ipv4[4];
    uint8_t ipv6[16];
    uint16_t port; /* host byte order */
    char label[MAX_HOST_LEN + 16];
} proxy_target_t;

static int socks5_handshake(int fd, const proxy_config_t *cfg,
                            const proxy_target_t *tgt, uint64_t deadline,
                            char *err_buf, size_t err_cap) {
    int has_auth = (cfg->username[0] != '\0');
    uint8_t greet[4];
    size_t glen;
    greet[0] = 0x05;
    if (has_auth) {
        greet[1] = 0x02;
        greet[2] = 0x00;
        greet[3] = 0x02;
        glen = 4;
    } else {
        greet[1] = 0x01;
        greet[2] = 0x00;
        glen = 3;
    }
    if (send_all(fd, greet, glen, deadline) != 0) {
        snprintf(err_buf, err_cap, "socks5 greet send failed: %d", errno);
        return -1;
    }

    uint8_t gresp[2];
    if (recv_all(fd, gresp, 2, deadline) != 0) {
        snprintf(err_buf, err_cap, "socks5 greet recv failed: %d", errno);
        return -1;
    }
    if (gresp[0] != 0x05 || gresp[1] == 0xFF) {
        snprintf(err_buf, err_cap, "socks5 method rejected (%u)", gresp[1]);
        errno = ECONNREFUSED;
        return -1;
    }

    if (gresp[1] == 0x02) {
        size_t ulen = strlen(cfg->username);
        size_t plen = strlen(cfg->password);
        if (ulen > 255 || plen > 255) {
            snprintf(err_buf, err_cap, "socks5 credentials too long");
            errno = EINVAL;
            return -1;
        }
        uint8_t auth_req[516];
        size_t pos = 0;
        auth_req[pos++] = 0x01;
        auth_req[pos++] = (uint8_t)ulen;
        memcpy(auth_req + pos, cfg->username, ulen); pos += ulen;
        auth_req[pos++] = (uint8_t)plen;
        memcpy(auth_req + pos, cfg->password, plen); pos += plen;
        if (send_all(fd, auth_req, pos, deadline) != 0) {
            snprintf(err_buf, err_cap, "socks5 auth send failed: %d", errno);
            return -1;
        }
        uint8_t aresp[2];
        if (recv_all(fd, aresp, 2, deadline) != 0) {
            snprintf(err_buf, err_cap, "socks5 auth recv failed: %d", errno);
            return -1;
        }
        if (aresp[1] != 0x00) {
            snprintf(err_buf, err_cap, "socks5 auth denied (%u)", aresp[1]);
            errno = EACCES;
            return -1;
        }
    } else if (gresp[1] != 0x00) {
        snprintf(err_buf, err_cap, "socks5 unsupported auth method (%u)", gresp[1]);
        errno = EPROTO;
        return -1;
    }

    uint8_t req[300];
    size_t rpos = 0;
    req[rpos++] = 0x05;
    req[rpos++] = 0x01; /* CONNECT */
    req[rpos++] = 0x00; /* RSV */
    if (tgt->is_domain) {
        size_t dlen = strlen(tgt->domain);
        if (dlen > 255) dlen = 255;
        req[rpos++] = 0x03;
        req[rpos++] = (uint8_t)dlen;
        memcpy(req + rpos, tgt->domain, dlen);
        rpos += dlen;
    } else if (tgt->is_ipv6) {
        req[rpos++] = 0x04;
        memcpy(req + rpos, tgt->ipv6, 16);
        rpos += 16;
    } else {
        req[rpos++] = 0x01;
        memcpy(req + rpos, tgt->ipv4, 4);
        rpos += 4;
    }
    req[rpos++] = (uint8_t)(tgt->port >> 8);
    req[rpos++] = (uint8_t)(tgt->port & 0xFF);

    if (send_all(fd, req, rpos, deadline) != 0) {
        snprintf(err_buf, err_cap, "socks5 connect send failed: %d", errno);
        return -1;
    }

    uint8_t hdr[4];
    if (recv_all(fd, hdr, 4, deadline) != 0) {
        snprintf(err_buf, err_cap, "socks5 reply hdr failed: %d", errno);
        return -1;
    }
    if (hdr[0] != 0x05 || hdr[1] != 0x00) {
        snprintf(err_buf, err_cap, "socks5 connect error rep=%u", hdr[1]);
        errno = ECONNREFUSED;
        return -1;
    }

    uint8_t trash[260];
    if (hdr[3] == 0x01) {
        if (recv_all(fd, trash, 6, deadline) != 0) return -1;
    } else if (hdr[3] == 0x04) {
        if (recv_all(fd, trash, 18, deadline) != 0) return -1;
    } else if (hdr[3] == 0x03) {
        uint8_t blen = 0;
        if (recv_all(fd, &blen, 1, deadline) != 0) return -1;
        if (recv_all(fd, trash, (size_t)blen + 2, deadline) != 0) return -1;
    } else {
        snprintf(err_buf, err_cap, "socks5 unknown bnd atyp=%u", hdr[3]);
        errno = EPROTO;
        return -1;
    }
    return 0;
}

static int http_connect_handshake(int fd, const proxy_config_t *cfg,
                                  const proxy_target_t *tgt, uint64_t deadline,
                                  char *err_buf, size_t err_cap) {
    char host_port[MAX_HOST_LEN + 32];
    if (tgt->is_domain) {
        snprintf(host_port, sizeof(host_port), "%s:%u", tgt->domain, tgt->port);
    } else if (tgt->is_ipv6) {
        char ip6[INET6_ADDRSTRLEN];
        inet_ntop(AF_INET6, tgt->ipv6, ip6, sizeof(ip6));
        snprintf(host_port, sizeof(host_port), "[%s]:%u", ip6, tgt->port);
    } else {
        snprintf(host_port, sizeof(host_port), "%u.%u.%u.%u:%u",
                 tgt->ipv4[0], tgt->ipv4[1], tgt->ipv4[2], tgt->ipv4[3], tgt->port);
    }

    char auth_hdr[768] = "";
    if (cfg->username[0] != '\0') {
        char raw[520];
        snprintf(raw, sizeof(raw), "%s:%s", cfg->username, cfg->password);
        char b64[720];
        base64_encode((const uint8_t *)raw, strlen(raw), b64, sizeof(b64));
        snprintf(auth_hdr, sizeof(auth_hdr), "Proxy-Authorization: Basic %s\r\n", b64);
    }

    char req[1280];
    int rlen = snprintf(req, sizeof(req),
        "CONNECT %s HTTP/1.1\r\n"
        "Host: %s\r\n"
        "Proxy-Connection: Keep-Alive\r\n"
        "%s\r\n",
        host_port, host_port, auth_hdr);
    if (rlen <= 0 || rlen >= (int)sizeof(req)) {
        errno = EINVAL;
        return -1;
    }
    if (send_all(fd, req, (size_t)rlen, deadline) != 0) {
        snprintf(err_buf, err_cap, "http connect send failed: %d", errno);
        return -1;
    }

    /* Read byte-by-byte until \r\n\r\n so we never over-read into TLS bytes */
    char resp[4096];
    size_t pos = 0;
    while (pos + 1 < sizeof(resp)) {
        char ch;
        if (recv_all(fd, &ch, 1, deadline) != 0) {
            snprintf(err_buf, err_cap, "http connect recv failed: %d", errno);
            return -1;
        }
        resp[pos++] = ch;
        if (pos >= 4 &&
            resp[pos - 4] == '\r' && resp[pos - 3] == '\n' &&
            resp[pos - 2] == '\r' && resp[pos - 1] == '\n') {
            break;
        }
    }
    resp[pos] = '\0';

    int code = 0;
    if (sscanf(resp, "HTTP/%*d.%*d %d", &code) != 1 || code < 200 || code >= 300) {
        snprintf(err_buf, err_cap, "http connect status=%d", code);
        errno = (code == 407) ? EACCES : ECONNREFUSED;
        return -1;
    }
    return 0;
}

/* ============================================================================
 * Interposed Functions: getaddrinfo, freeaddrinfo, connect
 * ============================================================================ */
static uint16_t parse_service_port(const char *service) {
    if (!service || !*service) return 0;
    char *end = NULL;
    long p = strtol(service, &end, 10);
    if (end != service && *end == '\0' && p >= 0 && p <= 65535) {
        return (uint16_t)p;
    }
    struct servent *se = getservbyname(service, "tcp");
    if (se) return ntohs((uint16_t)se->s_port);
    return 0;
}

int my_getaddrinfo(const char *node, const char *service,
                   const struct addrinfo *hints, struct addrinfo **res) {
    if (g_in_hook || !node || !*node || !res) {
        return getaddrinfo(node, service, hints, res);
    }

    proxy_config_t cfg;
    get_config(&cfg);
    if (!cfg.enabled || !cfg.fake_ip_enabled) {
        return getaddrinfo(node, service, hints, res);
    }

    if (hints) {
        if (hints->ai_flags & (AI_PASSIVE | AI_NUMERICHOST)) {
            return getaddrinfo(node, service, hints, res);
        }
        if (hints->ai_family != AF_UNSPEC && hints->ai_family != AF_INET) {
            return getaddrinfo(node, service, hints, res);
        }
        if (hints->ai_socktype != 0 && hints->ai_socktype != SOCK_STREAM) {
            return getaddrinfo(node, service, hints, res);
        }
    }

    if (is_ip_literal(node) || is_bypassed_domain(node, &cfg)) {
        return getaddrinfo(node, service, hints, res);
    }

    g_in_hook = 1;
    uint16_t port = parse_service_port(service);
    uint32_t fake_v4 = fakeip_alloc_or_get(node);
    g_in_hook = 0;

    if (fake_v4 == 0) {
        return getaddrinfo(node, service, hints, res);
    }

    fake_addrinfo_t *fa = (fake_addrinfo_t *)calloc(1, sizeof(fake_addrinfo_t));
    if (!fa) return EAI_MEMORY;

    fa->sin.sin_len = sizeof(struct sockaddr_in);
    fa->sin.sin_family = AF_INET;
    fa->sin.sin_port = htons(port);
    fa->sin.sin_addr.s_addr = htonl(fake_v4);

    fa->ai.ai_flags = 0;
    fa->ai.ai_family = AF_INET;
    fa->ai.ai_socktype = (hints && hints->ai_socktype) ? hints->ai_socktype : SOCK_STREAM;
    fa->ai.ai_protocol = (hints && hints->ai_protocol) ? hints->ai_protocol : IPPROTO_TCP;
    fa->ai.ai_addrlen = sizeof(struct sockaddr_in);
    fa->ai.ai_addr = (struct sockaddr *)&fa->sin;
    fa->ai.ai_canonname = NULL;
    fa->ai.ai_next = NULL;

    track_our_ptr(&fa->ai);
    *res = &fa->ai;
    return 0;
}

void my_freeaddrinfo(struct addrinfo *res) {
    if (!res) return;
    if (untrack_our_ptr(res)) {
        free(res);
        return;
    }
    freeaddrinfo(res);
}

static int resolve_proxy_ipv4(const char *host, struct in_addr *out) {
    if (inet_pton(AF_INET, host, out) == 1) return 1;
    if (ascii_strcasecmp_n(host, "localhost", 10) == 0) {
        inet_pton(AF_INET, "127.0.0.1", out);
        return 1;
    }
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, NULL, &hints, &res) == 0 && res) {
        *out = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
        freeaddrinfo(res);
        return 1;
    }
    return 0;
}

int my_connect(int fd, const struct sockaddr *address, socklen_t address_len) {
    if (g_in_hook || !address) {
        return connect(fd, address, address_len);
    }

    if (address->sa_family != AF_INET && address->sa_family != AF_INET6) {
        return connect(fd, address, address_len);
    }

    int sock_type = 0;
    socklen_t tlen = sizeof(sock_type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &sock_type, &tlen) != 0 ||
        sock_type != SOCK_STREAM) {
        return connect(fd, address, address_len);
    }

    proxy_config_t cfg;
    get_config(&cfg);
    if (!cfg.enabled) {
        return connect(fd, address, address_len);
    }

    proxy_target_t tgt;
    memset(&tgt, 0, sizeof(tgt));

    if (address->sa_family == AF_INET) {
        if (address_len < sizeof(struct sockaddr_in)) {
            return connect(fd, address, address_len);
        }
        const struct sockaddr_in *sin = (const struct sockaddr_in *)address;
        uint32_t h_ip = ntohl(sin->sin_addr.s_addr);
        tgt.port = ntohs(sin->sin_port);
        if (tgt.port == 0) return connect(fd, address, address_len);

        char dom[MAX_HOST_LEN];
        if (fakeip_lookup(h_ip, dom, sizeof(dom))) {
            tgt.is_domain = 1;
            snprintf(tgt.domain, sizeof(tgt.domain), "%s", dom);
            snprintf(tgt.label, sizeof(tgt.label), "%s:%u", dom, tgt.port);
        } else {
            if (is_bypassed_ipv4(h_ip)) {
                return connect(fd, address, address_len);
            }
            memcpy(tgt.ipv4, &sin->sin_addr.s_addr, 4);
            snprintf(tgt.label, sizeof(tgt.label), "%u.%u.%u.%u:%u",
                     tgt.ipv4[0], tgt.ipv4[1], tgt.ipv4[2], tgt.ipv4[3], tgt.port);
        }
    } else {
        if (address_len < sizeof(struct sockaddr_in6)) {
            return connect(fd, address, address_len);
        }
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)address;
        tgt.port = ntohs(sin6->sin6_port);
        if (tgt.port == 0) return connect(fd, address, address_len);

        uint32_t mapped_v4 = 0;
        if (is_v4_mapped_v6(&sin6->sin6_addr, &mapped_v4)) {
            char dom[MAX_HOST_LEN];
            if (fakeip_lookup(mapped_v4, dom, sizeof(dom))) {
                tgt.is_domain = 1;
                snprintf(tgt.domain, sizeof(tgt.domain), "%s", dom);
                snprintf(tgt.label, sizeof(tgt.label), "%s:%u", dom, tgt.port);
            } else if (is_bypassed_ipv4(mapped_v4)) {
                return connect(fd, address, address_len);
            } else {
                uint32_t net_v4 = htonl(mapped_v4);
                memcpy(tgt.ipv4, &net_v4, 4);
                snprintf(tgt.label, sizeof(tgt.label), "%u.%u.%u.%u:%u",
                         tgt.ipv4[0], tgt.ipv4[1], tgt.ipv4[2], tgt.ipv4[3], tgt.port);
            }
        } else {
            if (is_bypassed_ipv6(&sin6->sin6_addr)) {
                return connect(fd, address, address_len);
            }
            tgt.is_ipv6 = 1;
            memcpy(tgt.ipv6, sin6->sin6_addr.s6_addr, 16);
            char ip6[INET6_ADDRSTRLEN];
            inet_ntop(AF_INET6, tgt.ipv6, ip6, sizeof(ip6));
            snprintf(tgt.label, sizeof(tgt.label), "[%s]:%u", ip6, tgt.port);
        }
    }

    g_in_hook = 1;
    uint64_t t0 = now_ms_monotonic();
    uint64_t deadline = t0 + (uint64_t)cfg.timeout_ms;

    struct in_addr proxy_v4;
    if (!resolve_proxy_ipv4(cfg.host, &proxy_v4)) {
        g_in_hook = 0;
        write_log(cfg.type == PROXY_HTTP ? "HTTP" : "SOCKS5", "ERROR", tgt.label,
                  now_ms_monotonic() - t0, 0, "cannot resolve proxy host");
        errno = EHOSTUNREACH;
        return -1;
    }

    /* Self-connection guard */
    if (!tgt.is_domain && !tgt.is_ipv6 &&
        memcmp(tgt.ipv4, &proxy_v4.s_addr, 4) == 0 && tgt.port == cfg.port) {
        g_in_hook = 0;
        return connect(fd, address, address_len);
    }

    int orig_flags = fcntl(fd, F_GETFL, 0);
    if (orig_flags < 0) orig_flags = 0;
    int was_nonblock = (orig_flags & O_NONBLOCK) != 0;
    if (!was_nonblock) {
        fcntl(fd, F_SETFL, orig_flags | O_NONBLOCK);
    }

    int conn_rc = -1;
    if (address->sa_family == AF_INET) {
        struct sockaddr_in psin;
        memset(&psin, 0, sizeof(psin));
        psin.sin_len = sizeof(psin);
        psin.sin_family = AF_INET;
        psin.sin_port = htons(cfg.port);
        psin.sin_addr = proxy_v4;
        conn_rc = connect_with_timeout(fd, (struct sockaddr *)&psin, sizeof(psin), deadline);
    } else {
        /* Caller fd is AF_INET6: try ::ffff:<proxy_v4>, then ::1 if proxy is loopback */
        struct sockaddr_in6 psin6;
        memset(&psin6, 0, sizeof(psin6));
        psin6.sin6_len = sizeof(psin6);
        psin6.sin6_family = AF_INET6;
        psin6.sin6_port = htons(cfg.port);
        psin6.sin6_addr.s6_addr[10] = 0xFF;
        psin6.sin6_addr.s6_addr[11] = 0xFF;
        memcpy(psin6.sin6_addr.s6_addr + 12, &proxy_v4.s_addr, 4);
        conn_rc = connect_with_timeout(fd, (struct sockaddr *)&psin6, sizeof(psin6), deadline);
        if (conn_rc != 0 && (ntohl(proxy_v4.s_addr) >> 24) == 127) {
            memset(&psin6.sin6_addr, 0, sizeof(psin6.sin6_addr));
            psin6.sin6_addr.s6_addr[15] = 1;
            conn_rc = connect_with_timeout(fd, (struct sockaddr *)&psin6, sizeof(psin6), deadline);
        }
    }

    const char *proto_name = (cfg.type == PROXY_HTTP) ? "HTTP" : "SOCKS5";
    char err_buf[160] = "";

    if (conn_rc != 0) {
        snprintf(err_buf, sizeof(err_buf), "proxy tcp connect failed: %d", errno);
        int saved_errno = errno;
        if (!was_nonblock) fcntl(fd, F_SETFL, orig_flags);
        g_in_hook = 0;
        write_log(proto_name, "ERROR", tgt.label, now_ms_monotonic() - t0, 0, err_buf);
        errno = saved_errno;
        return -1;
    }

    int hs_rc;
    if (cfg.type == PROXY_HTTP) {
        hs_rc = http_connect_handshake(fd, &cfg, &tgt, deadline, err_buf, sizeof(err_buf));
    } else {
        hs_rc = socks5_handshake(fd, &cfg, &tgt, deadline, err_buf, sizeof(err_buf));
    }
    int saved_errno = errno;

    if (!was_nonblock) {
        fcntl(fd, F_SETFL, orig_flags);
    }
    g_in_hook = 0;

    uint64_t elapsed = now_ms_monotonic() - t0;
    if (hs_rc != 0) {
        write_log(proto_name, "ERROR", tgt.label, elapsed, 0, err_buf);
        errno = saved_errno;
        return -1;
    }

    write_log(proto_name, "PROXY", tgt.label, elapsed, 1, NULL);
    return 0;
}

DYLD_INTERPOSE(my_connect, connect)
DYLD_INTERPOSE(my_getaddrinfo, getaddrinfo)
DYLD_INTERPOSE(my_freeaddrinfo, freeaddrinfo)
