// rpc - local JSON-RPC control plane (loopback TCP, discovery file).
//
// Accept/read on the main loop via accept_timeout + Poll; commands enqueue
// EventCommand and complete via rpc_complete. Does not import runtime.
import "event";
import "json";
import "net";
import "os";
import "fs";
import "path";
import "str";

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <unistd.h>
#include <signal.h>
#include <strings.h>

enum {
	RpcMaxConns = 8,
	RpcMaxPending = 32,
	RpcMaxPrompts = 8,
	RpcReadCap = 64 * 1024,
	RpcPathMax = 4096,
	RpcTokenLen = 32,
	RpcInstanceMax = 64,
	RpcAddrMax = 128
};

const char[..] rpc_app_version =
#embed "../VERSION"
;

/* Result minted into p, or NULL + set *err for JSON-RPC error message. */
typedef JsonValue* (*RpcHookFn)([[region]] Pool* p, const char* method, const JsonValue* params, const char** err);

struct RpcConn {
	bool open;
	bool authed;
	char[..] buf;
};

struct RpcPending {
	bool used;
	uint64_t rpc_id;
	int conn;
	char[..] req_text;
};

static JsonValue* rpc_json_i64([[region]] Pool* p, int64_t n) {
	char buf[32] = {
		0
	};
	char* w = buf + sizeof(buf) - 1;
	*w = 0;
	uint64_t v = n < 0 ? (uint64_t)(-(n + 1)) + 1 : (uint64_t)n;
	do {
		w--;
		*w = (char)('0' + (v % 10));
		v = v / 10;
	} while (v != 0);
	if (n < 0) {
		w--;
		*w = '-';
	}
	return json_number(p, ranged(w, (size_t)(buf + sizeof(buf) - 1 - w)));
}

static bool rpc_send_text(int idx, const char[..] json_text) {
	char hdr[64] = {
		0
	};
	int hn = snprintf(hdr, sizeof(hdr), "Content-Length: %zu\r\n\r\n", len(json_text));
	if (hn <= 0 || hn >= (int)sizeof(hdr)) {
		return false;
	}
	if (!rpc_write_raw(idx, ranged(hdr, hn))) {
		return false;
	}
	return rpc_write_raw(idx, json_text);
}

static bool rpc_send_value(int idx, [[region]] Pool* p, const JsonValue* obj) {
	auto (text, err) = obj.stringify(p);
	if (err.code != JsonOk) {
		return false;
	}
	return rpc_send_text(idx, text);
}

static void rpc_reply_result(int idx, [[region]] Pool* p, const JsonValue* id, JsonValue* result) {
	JsonValue* obj = json_object(p);
	if (obj == NULL) {
		return;
	}
	if (!obj.set(p, "jsonrpc", json_string(p, "2.0"))) {
		return;
	}
	if (id != NULL) {
		auto (id_text, ierr) = id.stringify(p);
		if (ierr.code == JsonOk) {
			auto (idc, perr) = json_parse(p, id_text);
			if (perr.code == JsonOk) {
				(void)obj.set(p, "id", idc);
			} else {
				(void)obj.set(p, "id", json_null(p));
			}
		} else {
			(void)obj.set(p, "id", json_null(p));
		}
	} else {
		(void)obj.set(p, "id", json_null(p));
	}
	if (result == NULL) {
		result = json_null(p);
	}
	(void)obj.set(p, "result", result);
	(void)rpc_send_value(idx, p, obj);
}

static void rpc_reply_error(int idx, [[region]] Pool* p, const JsonValue* id, int code, const char* message) {
	JsonValue* obj = json_object(p);
	JsonValue* err = json_object(p);
	if (obj == NULL || err == NULL) {
		return;
	}
	(void)err.set(p, "code", rpc_json_i64(p, code));
	(void)err.set(p, "message", json_string(p, str_from_cstr(message != NULL ? message : "error")));
	(void)obj.set(p, "jsonrpc", json_string(p, "2.0"));
	if (id != NULL) {
		auto (id_text, ierr) = id.stringify(p);
		if (ierr.code == JsonOk) {
			auto (idc, perr) = json_parse(p, id_text);
			if (perr.code == JsonOk) {
				(void)obj.set(p, "id", idc);
			} else {
				(void)obj.set(p, "id", json_null(p));
			}
		} else {
			(void)obj.set(p, "id", json_null(p));
		}
	} else {
		(void)obj.set(p, "id", json_null(p));
	}
	(void)obj.set(p, "error", err);
	(void)rpc_send_value(idx, p, obj);
}

struct RpcPrompt {
	bool used;
	uint64_t prompt_id;
	int conn;
};

static Listener g_ln;
static bool g_ln_open;
static bool g_enabled;
static char g_token[RpcTokenLen + 1];
static char g_instance[RpcInstanceMax];
static char g_bind[RpcAddrMax];
static char g_address[RpcAddrMax];
static char g_discovery_path[RpcPathMax];
static File g_files[RpcMaxConns];
static RpcConn g_conns[RpcMaxConns];
static RpcPending g_pending[RpcMaxPending];
static RpcPrompt g_prompts[RpcMaxPrompts];
static uint64_t g_next_rpc_id = 1;
static uint64_t g_next_prompt_id = 1;
static RpcHookFn g_hook;
static pid_t g_pid;

static void rpc_conn_reset_at(int idx) {
	if (idx < 0 || idx >= RpcMaxConns) {
		return;
	}
	if (g_conns[idx].open) {
		g_files[idx].close();
		g_conns[idx].open = false;
	}
	g_conns[idx].authed = false;
	str_free(&g_conns[idx].buf);
	g_conns[idx].buf = str_empty();
}

static void rpc_pending_clear(RpcPending* p) {
	if (p == NULL) {
		return;
	}
	str_free(&p.req_text);
	p.req_text = str_empty();
	p.used = false;
	p.rpc_id = 0;
	p.conn = -1;
}

static void rpc_clear_all_pending() {
	int i = 0;
	for (; i < RpcMaxPending; i++) {
		rpc_pending_clear(&g_pending[i]);
	}
}

static void rpc_prompt_clear(RpcPrompt *p) {
	if (p == NULL) {
		return;
	}
	p.used = false;
	p.prompt_id = 0;
	p.conn = -1;
}

static void rpc_clear_all_prompts() {
	int i = 0;
	for (; i < RpcMaxPrompts; i++) {
		rpc_prompt_clear(&g_prompts[i]);
	}
}

static RpcPrompt *rpc_prompt_find(uint64_t id) {
	int i = 0;
	for (; i < RpcMaxPrompts; i++) {
		if (g_prompts[i].used && g_prompts[i].prompt_id == id) {
			return &g_prompts[i];
		}
	}
	return NULL;
}

static RpcPrompt *rpc_prompt_alloc(uint64_t id, int conn) {
	int i = 0;
	for (; i < RpcMaxPrompts; i++) {
		if (!g_prompts[i].used) {
			g_prompts[i].used = true;
			g_prompts[i].prompt_id = id;
			g_prompts[i].conn = conn;
			return &g_prompts[i];
		}
	}
	return NULL;
}

static int rpc_conn_slot() {
	int i = 0;
	for (; i < RpcMaxConns; i++) {
		if (!g_conns[i].open) {
			return i;
		}
	}
	return -1;
}

static RpcPending* rpc_pending_alloc(uint64_t id, int conn, const char[..] req_text) {
	for (int i = 0; i < RpcMaxPending; i++) {
		if (!g_pending[i].used) {
			auto (copy, ok) = str_dup(req_text);
			if (!ok) {
				return NULL;
			}
			g_pending[i].used = true;
			g_pending[i].rpc_id = id;
			g_pending[i].conn = conn;
			g_pending[i].req_text = copy;
			return &g_pending[i];
		}
	}
	return NULL;
}

static RpcPending *rpc_pending_find(uint64_t id) {
	int i = 0;
	for (; i < RpcMaxPending; i++) {
		if (g_pending[i].used && g_pending[i].rpc_id == id) {
			return &g_pending[i];
		}
	}
	return NULL;
}

static bool rpc_buf_append(int idx, const char[..] data) {
	if (idx < 0 || idx >= RpcMaxConns) {
		return false;
	}
	if (len(g_conns[idx].buf) + len(data) > RpcReadCap) {
		return false;
	}
	return str_append(&g_conns[idx].buf, data);
}

static void rpc_buf_consume(int idx, size_t n) {
	if (idx < 0 || idx >= RpcMaxConns || n == 0) {
		return;
	}
	{
	size_t old = len(g_conns[idx].buf);
	if (n >= old) {
		str_free(&g_conns[idx].buf);
		g_conns[idx].buf = str_empty();
		return;
	}
	memmove(ptr(g_conns[idx].buf), ptr(g_conns[idx].buf) + n, old - n);
	g_conns[idx].buf = ranged(ptr(g_conns[idx].buf), old - n, cap(g_conns[idx].buf));
	}
}

static (const char[..], size_t, bool) rpc_take_frame(int idx) {
	const char[..] buf = g_conns[idx].buf;
	size_t n = len(buf);
	size_t hdr_end = 0;
	size_t body_len = 0;
	size_t i = 0;
	bool found = false;

	if (n == 0) {
		return (ranged((const char *)0, 0), 0, false);
	}
	for (; i + 3 < n; i++) {
		if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n') {
			hdr_end = i;
			found = true;
			break;
		}
	}
	if (!found) {
		return (ranged((const char *)0, 0), 0, false);
	}
	/* hdr_end indexes the first \r of the blank line (\r\n\r\n). Header
	 * bytes are buf[0..hdr_end); a line may run up to that \r. */
	i = 0;
	while (i < hdr_end) {
		size_t line_end = i;
		while (line_end < hdr_end) {
			if (buf[line_end] == '\r' && line_end + 1 < hdr_end &&
				buf[line_end + 1] == '\n') {
				break;
			}
			line_end++;
		}
		if (line_end >= i + 15) {
			const char[..] line = buf[i..line_end];
			if (line.starts_with("Content-Length:") ||
				line.starts_with("content-length:")) {
				size_t num = i + 15;
				while (num < line_end && (buf[num] == ' ' || buf[num] == '\t')) {
					num++;
				}
				body_len = 0;
				while (num < line_end && buf[num] >= '0' && buf[num] <= '9') {
					body_len = body_len * 10 + (size_t)(buf[num] - '0');
					num++;
				}
			}
		}
		if (line_end + 2 <= hdr_end) {
			i = line_end + 2;
		} else {
			break;
		}
	}
	{
		size_t total = hdr_end + 4 + body_len;
		if (n < total) {
			return (ranged((const char *)0, 0), 0, false);
		}
		return (buf[(hdr_end + 4)..(hdr_end + 4 + body_len)], total, true);
	}
}

static bool rpc_write_raw(int idx, const char[..] data) {
	size_t off = 0;
	size_t n = len(data);
	if (idx < 0 || idx >= RpcMaxConns || !g_conns[idx].open) {
		return false;
	}
	while (off < n) {
		auto (nw, ok) = g_files[idx].write(data[off..]);
		if (!ok || nw <= 0) {
			return false;
		}
		off += (size_t)nw;
	}
	return true;
}

static void rpc_gen_token(char *dst, size_t cap) {
	if (dst == NULL || cap < 17) {
		return;
	}
	{
		unsigned int a = (unsigned int)getpid();
		unsigned int b = (unsigned int)os_mono_ns() ^ (unsigned int)(uintptr_t)&g_token;
		snprintf(dst, cap, "%08x%08x", a, b ^ 0xA5A5A5A5u);
	}
}

static bool rpc_mkdir_p_jem(const char[..] runtime) {
	pool p {
		auto (dir, ok) = path_join(&p, runtime, "jem");
		if (!ok) {
			return false;
		}
		{
			auto (info, sok) = fs_stat(dir);
			(void)info;
			if (sok) {
				return true;
			}
		}
		return fs_mkdir(dir);
	}
}

static bool rpc_pid_alive(pid_t pid) {
	if (pid <= 0) {
		return false;
	}
	return kill(pid, 0) == 0;
}

static void rpc_discovery_remove() {
	if (g_discovery_path[0] != 0) {
		(void)fs_remove(ranged(g_discovery_path, strlen(g_discovery_path)));
		g_discovery_path[0] = 0;
	}
}

static bool rpc_discovery_write() {
	pool p {
		auto (rt, rok) = os_runtime_dir(&p);
		char pathbuf[RpcPathMax] = {0};
		if (!rok) {
			return false;
		}
		if (!rpc_mkdir_p_jem(rt)) {
			return false;
		}
		{
		int n = snprintf(pathbuf, sizeof(pathbuf), "%.*s/jem/%s.json",
			(int)len(rt), ptr(rt), g_instance);
		if (n <= 0 || n >= (int)sizeof(pathbuf)) {
			return false;
		}
		{
			auto (rf, rok2) = file_open(ranged(pathbuf, n), OpenRead);
			defer rf.close();
			if (rok2) {
				char oldbuf[512] = {
					0
				};
				auto (nr, ok) = rf.read(ranged(oldbuf, sizeof(oldbuf) - 1));
				if (ok && nr > 0) {
					pool scratch {
						auto (prev, perr) = json_parse(&scratch, ranged(oldbuf, (size_t)nr));
						if (perr.code == JsonOk) {
							auto (pidv, found) = prev.get("pid");
							if (found) {
								auto (pd, nok) = pidv.as_i64();
								if (nok) {
									pid_t op = (pid_t)pd;
									if (op != g_pid && rpc_pid_alive(op)) {
										return false;
									}
								}
							}
						}
					}
				}
				(void)fs_remove(ranged(pathbuf, n));
			}
		}
		pool disc {
			JsonValue* obj = json_object(&disc);
			if (obj == NULL) {
				return false;
			}
			if (!obj.set(&disc, "pid", rpc_json_i64(&disc, g_pid))) {
				return false;
			}
			{
				const char[..] ver = rpc_app_version;
				char vbuf[32] = {
					0
				};
				size_t vn = len(ver);
				while (vn > 0 && (ver[vn - 1] == '\n' || ver[vn - 1] == '\r')) {
					vn--;
				}
				snprintf(vbuf, sizeof(vbuf), "%.*s", (int)vn, ptr(ver));
				if (!obj.set(&disc, "version", json_string(&disc, str_from_cstr(vbuf))) ||
					!obj.set(&disc, "token", json_string(&disc, str_from_cstr(g_token))) ||
					!obj.set(&disc, "transport", json_string(&disc, "tcp")) ||
					!obj.set(&disc, "address", json_string(&disc, str_from_cstr(g_address)))) {
					return false;
				}
			}
			auto (text, terr) = obj.stringify(&disc);
			if (terr.code != JsonOk) {
				return false;
			}
			auto (w, wok) = writer_open(ranged(pathbuf, n),
				OpenWrite | OpenCreate | OpenTrunc, 0);
			if (!wok) {
				return false;
			}
			auto (nw, ok) = w.write(text);
			(void)nw;
			w.close();
			if (!ok) {
				return false;
			}
			cstr_write(g_discovery_path, ranged(pathbuf, n));
			return true;
		}
		}
	}
}

void rpc_set_hook(RpcHookFn fn) {
	g_hook = fn;
}

bool rpc_is_enabled() {
	return g_enabled && g_ln_open;
}

const char *rpc_bound_address() {
	return g_address;
}

const char *rpc_get_discovery_path() {
	return g_discovery_path;
}

const char *rpc_get_token() {
	return g_token;
}

void rpc_shutdown() {
	int i = 0;
	rpc_clear_all_pending();
	rpc_clear_all_prompts();
	for (; i < RpcMaxConns; i++) {
		rpc_conn_reset_at(i);
	}
	if (g_ln_open) {
		g_ln.close();
		g_ln_open = false;
	}
	rpc_discovery_remove();
	g_enabled = false;
	g_address[0] = 0;
}

bool rpc_init(const char[..] bind_addr, const char[..] instance, const char[..] token_override) {
	pool p {
		rpc_shutdown();
		g_pid = getpid();
		g_next_rpc_id = 1;
		g_next_prompt_id = 1;
		g_hook = NULL;

		if (len(instance) == 0) {
			cstr_write(g_instance, "default");
		} else {
			size_t n = len(instance);
			if (n >= sizeof(g_instance)) {
				n = sizeof(g_instance) - 1;
			}
			memcpy(g_instance, ptr(instance), n);
			g_instance[n] = 0;
		}
		if (len(bind_addr) == 0) {
			cstr_write(g_bind, "127.0.0.1:0");
		} else {
			size_t n = len(bind_addr);
			if (n >= sizeof(g_bind)) {
				n = sizeof(g_bind) - 1;
			}
			memcpy(g_bind, ptr(bind_addr), n);
			g_bind[n] = 0;
		}
		if (len(token_override) > 0) {
			size_t n = len(token_override);
			if (n > RpcTokenLen) {
				n = RpcTokenLen;
			}
			memcpy(g_token, ptr(token_override), n);
			g_token[n] = 0;
		} else {
			rpc_gen_token(g_token, sizeof(g_token));
		}

		{
			auto (ln, ok) = net_listen("tcp", ranged(g_bind, strlen(g_bind)));
			if (!ok) {
				return false;
			}
			g_ln = ln;
			g_ln_open = true;
		}
		{
			auto (addr, aok) = g_ln.addr(&p);
			if (!aok || len(addr) == 0 || len(addr) >= sizeof(g_address)) {
				rpc_shutdown();
				return false;
			}
			memcpy(g_address, ptr(addr), len(addr));
			g_address[len(addr)] = 0;
		}
		if (!rpc_discovery_write()) {
			rpc_shutdown();
			return false;
		}
		g_enabled = true;
		return true;
	}
}

static JsonValue* rpc_caps_result([[region]] Pool* p) {
	JsonValue* obj = json_object(p);
	JsonValue* methods = json_array(p);
	const char* names[] = {
		"initialize",
		"capabilities",
		"command.list",
		"command.run",
		"prompt.reply",
		"buffer.list",
		"buffer.current",
		"buffer.get",
		NULL
	};
	if (obj == NULL || methods == NULL) {
		return NULL;
	}
	{
		const char[..] ver = rpc_app_version;
		char vbuf[32] = {
			0
		};
		size_t vn = len(ver);
		while (vn > 0 && (ver[vn - 1] == '\n' || ver[vn - 1] == '\r')) {
			vn--;
		}
		snprintf(vbuf, sizeof(vbuf), "%.*s", (int)vn, ptr(ver));
		if (!obj.set(p, "version", json_string(p, str_from_cstr(vbuf)))) {
			return NULL;
		}
	}
	for (int i = 0; names[i] != NULL; i++) {
		if (!methods.push(p, json_string(p, str_from_cstr(names[i])))) {
			return NULL;
		}
	}
	if (!obj.set(p, "methods", methods) || !obj.set(p, "transport", json_string(p, "tcp"))) {
		return NULL;
	}
	return obj;
}

static bool rpc_token_match(const JsonValue* params) {
	if (params == NULL || params.kind() != JsonObject) {
		return false;
	}
	auto (tok, found) = params.get("token");
	if (!found) {
		return false;
	}
	auto (s, ok) = tok.as_string();
	if (!ok) {
		return false;
	}
	return s.eq(str_from_cstr(g_token));
}

static void rpc_handle_request(int conn_idx, [[region]] Pool* p, JsonValue* req, const char[..] req_text) {
	if (conn_idx < 0 || conn_idx >= RpcMaxConns || req == NULL) {
		return;
	}
	if (!g_conns[conn_idx].open) {
		return;
	}
	if (req.kind() != JsonObject) {
		rpc_reply_error(conn_idx, p, NULL, -32600, "Invalid Request");
		return;
	}
	auto (id, has_id_field) = req.get("id");
	bool has_id = has_id_field && id != NULL && id.kind() != JsonNull;
	auto (method_v, has_method) = req.get("method");
	JsonValue* params = NULL;
	{
		auto (pv, pf) = req.get("params");
		if (pf) {
			params = pv;
		}
	}
	if (!has_method || method_v == NULL || method_v.kind() != JsonString) {
		if (has_id) {
			rpc_reply_error(conn_idx, p, id, -32600, "Invalid Request");
		}
		return;
	}
	auto (method_s, mok) = method_v.as_string();
	if (!mok) {
		return;
	}
	const char* method = p.cstr(method_s);

	if (strcmp(method, "initialize") == 0) {
		if (!rpc_token_match(params)) {
			if (has_id) {
				rpc_reply_error(conn_idx, p, id, -32001, "unauthorized");
			}
			rpc_conn_reset_at(conn_idx);
			return;
		}
		g_conns[conn_idx].authed = true;
		if (has_id) {
			rpc_reply_result(conn_idx, p, id, rpc_caps_result(p));
		}
		return;
	}

	if (!g_conns[conn_idx].authed) {
		if (has_id) {
			rpc_reply_error(conn_idx, p, id, -32001, "unauthorized");
		}
		return;
	}

	if (strcmp(method, "capabilities") == 0) {
		if (has_id) {
			rpc_reply_result(conn_idx, p, id, rpc_caps_result(p));
		}
		return;
	}

	if (strcmp(method, "command.run") == 0) {
		bool f = false;
		int narg = 1;
		if (!has_id) {
			return;
		}
		if (params == NULL || params.kind() != JsonObject) {
			rpc_reply_error(conn_idx, p, id, -32602, "Invalid params");
			return;
		}
		auto (name_v, name_ok) = params.get("name");
		if (!name_ok || name_v.kind() != JsonString) {
			rpc_reply_error(conn_idx, p, id, -32602, "Invalid params");
			return;
		}
		auto (name_s, nsok) = name_v.as_string();
		if (!nsok) {
			rpc_reply_error(conn_idx, p, id, -32602, "Invalid params");
			return;
		}
		const char* name = p.cstr(name_s);
		{
			auto (fv, ff) = params.get("f");
			if (ff && fv.kind() == JsonBool) {
				auto (bv, bok) = fv.as_bool();
				if (bok) {
					f = bv;
				}
			}
		}
		{
			auto (nv, nf) = params.get("n");
			if (nf) {
				auto (nd, nok) = nv.as_i64();
				if (nok) {
					narg = (int)nd;
					if (narg < 1) {
						narg = 1;
					}
				}
			}
		}
		uint64_t rid = g_next_rpc_id++;
		if (rid == 0) {
			rid = g_next_rpc_id++;
		}
		if (rpc_pending_alloc(rid, conn_idx, req_text) == NULL) {
			rpc_reply_error(conn_idx, p, id, -32000, "too many pending requests");
			return;
		}
		if (!event_enqueue(event_command(name, f, narg, rid))) {
			RpcPending* pend = rpc_pending_find(rid);
			rpc_reply_error(conn_idx, p, id, -32000, "event queue full");
			if (pend != NULL) {
				rpc_pending_clear(pend);
			}
			return;
		}
		return;
	}

	if (strcmp(method, "prompt.reply") == 0) {
		const char* value = NULL;
		bool has_yes = false;
		bool yes = false;
		bool cancelled = false;
		if (!has_id) {
			return;
		}
		if (params == NULL || params.kind() != JsonObject) {
			rpc_reply_error(conn_idx, p, id, -32602, "Invalid params");
			return;
		}
		auto (idv, idf) = params.get("id");
		if (!idf) {
			rpc_reply_error(conn_idx, p, id, -32602, "Invalid params");
			return;
		}
		auto (pn, pok) = idv.as_i64();
		if (!pok || pn < 1) {
			rpc_reply_error(conn_idx, p, id, -32602, "Invalid params");
			return;
		}
		uint64_t prompt_id = (uint64_t)pn;
		RpcPrompt* sess = rpc_prompt_find(prompt_id);
		if (sess == NULL || sess.conn != conn_idx) {
			rpc_reply_error(conn_idx, p, id, -32000, "unknown prompt");
			return;
		}
		{
			auto (cv, cf) = params.get("cancelled");
			if (cf && cv.kind() == JsonBool) {
				auto (bv, bok) = cv.as_bool();
				if (bok) {
					cancelled = bv;
				}
			}
		}
		{
			auto (yv, yf) = params.get("yes");
			if (yf && yv.kind() == JsonBool) {
				auto (bv, bok) = yv.as_bool();
				if (bok) {
					has_yes = true;
					yes = bv;
				}
			}
		}
		{
			JsonValue* vv = NULL;
			auto (a, af) = params.get("value");
			auto (b, bf) = params.get("text");
			auto (c, cf) = params.get("path");
			if (af) {
				vv = a;
			} else if (bf) {
				vv = b;
			} else if (cf) {
				vv = c;
			}
			if (vv != NULL && vv.kind() == JsonString) {
				auto (s, sok) = vv.as_string();
				if (sok) {
					value = p.cstr(s);
				}
			}
		}
		uint64_t rid = g_next_rpc_id++;
		if (rid == 0) {
			rid = g_next_rpc_id++;
		}
		if (rpc_pending_alloc(rid, conn_idx, req_text) == NULL) {
			rpc_reply_error(conn_idx, p, id, -32000, "too many pending requests");
			return;
		}
		if (!event_enqueue(event_prompt_reply(prompt_id, rid, value, has_yes, yes, cancelled))) {
			RpcPending* pend = rpc_pending_find(rid);
			rpc_reply_error(conn_idx, p, id, -32000, "event queue full");
			if (pend != NULL) {
				rpc_pending_clear(pend);
			}
			return;
		}
		return;
	}

	if (strcmp(method, "command.list") == 0 ||
		strcmp(method, "buffer.list") == 0 ||
		strcmp(method, "buffer.current") == 0 ||
		strcmp(method, "buffer.get") == 0) {
		const char* err = NULL;
		if (!has_id) {
			return;
		}
		if (g_hook == NULL) {
			rpc_reply_error(conn_idx, p, id, -32603, "hooks not registered");
			return;
		}
		JsonValue* result = g_hook(p, method, params, &err);
		if (result == NULL) {
			rpc_reply_error(conn_idx, p, id, -32000, err != NULL ? err : "error");
		} else {
			rpc_reply_result(conn_idx, p, id, result);
		}
		return;
	}

	if (has_id) {
		rpc_reply_error(conn_idx, p, id, -32601, "Method not found");
	}
}

(JsonValue*, bool) rpc_pending_params([[region]] Pool* p, uint64_t rpc_id) {
	RpcPending* pend = rpc_pending_find(rpc_id);
	if (p == NULL || pend == NULL || len(pend.req_text) == 0) {
		return (NULL, false);
	}
	auto (req, err) = json_parse(p, pend.req_text);
	if (err.code != JsonOk || req.kind() != JsonObject) {
		return (NULL, false);
	}
	return req.get("params");
}

bool rpc_pending_interactive(uint64_t rpc_id) {
	pool p {
		auto (params, ok) = rpc_pending_params(&p, rpc_id);
		if (!ok || params == NULL || params.kind() != JsonObject) {
			return false;
		}
		auto (iv, found) = params.get("interactive");
		if (!found || iv.kind() != JsonBool) {
			return false;
		}
		auto (interactive, bok) = iv.as_bool();
		return bok && interactive;
	}
}

(JsonValue*, bool) rpc_pending_args([[region]] Pool* p, uint64_t rpc_id) {
	auto (params, ok) = rpc_pending_params(p, rpc_id);
	if (!ok || params == NULL || params.kind() != JsonObject) {
		return (NULL, false);
	}
	auto (args, found) = params.get("args");
	if (!found || args.kind() != JsonObject) {
		return (NULL, false);
	}
	return (args, true);
}

void rpc_complete(uint64_t rpc_id, bool ok, const char* error_message) {
	if (rpc_id == 0) {
		return;
	}
	RpcPending* pend = rpc_pending_find(rpc_id);
	if (pend == NULL) {
		return;
	}
	if (pend.conn < 0 || pend.conn >= RpcMaxConns || !g_conns[pend.conn].open) {
		rpc_pending_clear(pend);
		return;
	}
	pool p {
		auto (req, err) = json_parse(&p, pend.req_text);
		JsonValue* id = NULL;
		if (err.code == JsonOk && req.kind() == JsonObject) {
			auto (idv, idf) = req.get("id");
			if (idf) {
				id = idv;
			}
		}
		if (!ok) {
			rpc_reply_error(pend.conn, &p, id, -32002,
				error_message != NULL ? error_message : "command failed");
			rpc_pending_clear(pend);
			return;
		}
		JsonValue* result = json_object(&p);
		if (result == NULL || !result.set(&p, "ok", json_bool(&p, true))) {
			rpc_reply_error(pend.conn, &p, id, -32603, "out of memory");
			rpc_pending_clear(pend);
			return;
		}
		rpc_reply_result(pend.conn, &p, id, result);
		rpc_pending_clear(pend);
	}
}

uint64_t rpc_offer_prompt(uint64_t rpc_id, const char* kind, const char* message) {
	if (rpc_id == 0) {
		return 0;
	}
	RpcPending* pend = rpc_pending_find(rpc_id);
	if (pend == NULL) {
		return 0;
	}
	if (pend.conn < 0 || pend.conn >= RpcMaxConns || !g_conns[pend.conn].open) {
		rpc_pending_clear(pend);
		return 0;
	}
	uint64_t prompt_id = g_next_prompt_id++;
	if (prompt_id == 0) {
		prompt_id = g_next_prompt_id++;
	}
	if (rpc_prompt_alloc(prompt_id, pend.conn) == NULL) {
		pool p {
			auto (req, err) = json_parse(&p, pend.req_text);
			JsonValue* id = NULL;
			if (err.code == JsonOk && req.kind() == JsonObject) {
				auto (idv, idf) = req.get("id");
				if (idf) {
					id = idv;
				}
			}
			rpc_reply_error(pend.conn, &p, id, -32000, "too many prompts");
		}
		rpc_pending_clear(pend);
		return 0;
	}
	pool p {
		auto (req, err) = json_parse(&p, pend.req_text);
		JsonValue* id = NULL;
		if (err.code == JsonOk && req.kind() == JsonObject) {
			auto (idv, idf) = req.get("id");
			if (idf) {
				id = idv;
			}
		}
		JsonValue* result = json_object(&p);
		JsonValue* prompt = json_object(&p);
		if (result == NULL || prompt == NULL) {
			rpc_prompt_clear(rpc_prompt_find(prompt_id));
			rpc_reply_error(pend.conn, &p, id, -32603, "out of memory");
			rpc_pending_clear(pend);
			return 0;
		}
		if (!prompt.set(&p, "id", rpc_json_i64(&p, (int64_t)prompt_id)) ||
			!prompt.set(&p, "kind", json_string(&p, str_from_cstr(kind != NULL ? kind : "string"))) ||
			!prompt.set(&p, "message", json_string(&p, str_from_cstr(message != NULL ? message : ""))) ||
			!result.set(&p, "status", json_string(&p, "prompt")) ||
			!result.set(&p, "prompt", prompt)) {
			rpc_prompt_clear(rpc_prompt_find(prompt_id));
			rpc_reply_error(pend.conn, &p, id, -32603, "out of memory");
			rpc_pending_clear(pend);
			return 0;
		}
		rpc_reply_result(pend.conn, &p, id, result);
		rpc_pending_clear(pend);
		return prompt_id;
	}
}

void rpc_prompt_close(uint64_t prompt_id) {
	RpcPrompt* pr = rpc_prompt_find(prompt_id);
	if (pr != NULL) {
		rpc_prompt_clear(pr);
	}
}

bool rpc_prompt_active(uint64_t prompt_id) {
	return rpc_prompt_find(prompt_id) != NULL;
}

static void rpc_process_conn(int idx) {
	char chunk[4096] = {
		0
	};
	if (!g_conns[idx].open) {
		return;
	}
	{
		auto (nr, ok) = g_files[idx].read(ranged(chunk, sizeof(chunk)));
		if (!ok) {
			rpc_conn_reset_at(idx);
			return;
		}
		if (nr == 0) {
			rpc_conn_reset_at(idx);
			return;
		}
		if (!rpc_buf_append(idx, ranged(chunk, nr))) {
			rpc_conn_reset_at(idx);
			return;
		}
	}
	for (;;) {
		auto (body, total, ready) = rpc_take_frame(idx);
		if (!ready) {
			break;
		}
		auto (owned, copied) = str_dup(body);
		rpc_buf_consume(idx, total);
		if (!copied) {
			pool p {
				rpc_reply_error(idx, &p, NULL, -32603, "out of memory");
			}
			continue;
		}
		defer str_free(&owned);
		pool p {
			auto (req, err) = json_parse(&p, owned);
			if (err.code != JsonOk) {
				rpc_reply_error(idx, &p, NULL, -32700, "Parse error");
			} else {
				rpc_handle_request(idx, &p, req, owned);
			}
		}
		if (!g_conns[idx].open) {
			return;
		}
	}
}

void rpc_poll() {
	Poll pol = {0};

	if (!g_enabled || !g_ln_open) {
		return;
	}

	for (;;) {
		auto (conn, ok) = g_ln.accept_timeout(0);
		if (!ok) {
			break;
		}
		{
			int slot = rpc_conn_slot();
			if (slot >= 0) {
				g_files[slot] = conn;
				g_conns[slot].open = true;
				g_conns[slot].authed = false;
				str_free(&g_conns[slot].buf);
				g_conns[slot].buf = str_empty();
			} else {
				conn.close();
			}
		}
	}

	pol.init();
	{
		int i = 0;
		for (; i < RpcMaxConns; i++) {
			if (g_conns[i].open) {
				(void)pol.add_file(&g_files[i], PollIn);
			}
		}
	}
	{
		auto (ready, ok) = pol.wait(0);
		if (!ok || ready <= 0) {
			pol.close();
			return;
		}
		{
		int i = 0;
		for (; i < pol.ready_count(); i++) {
			auto (file, events) = pol.ready_file(i);
			int j = 0;
			if (file == NULL) {
				continue;
			}
			for (; j < RpcMaxConns; j++) {
				if (g_conns[j].open && &g_files[j] == file) {
					if ((events & (PollHup | PollErr)) != 0 &&
						(events & PollIn) == 0) {
						rpc_conn_reset_at(j);
					} else {
						rpc_process_conn(j);
					}
					break;
				}
			}
		}
		}
	}
	pol.close();
}
