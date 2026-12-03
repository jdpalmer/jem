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

/* Owned JSON result, or NULL + set *err for JSON-RPC error message. */
typedef JsonValue *(*RpcHookFn)(const char *method, const JsonValue *params, const char **err);

struct RpcConn {
	bool open;
	bool authed;
	char[..] buf;
};

struct RpcPending {
	bool used;
	uint64_t rpc_id;
	int conn;
	JsonValue *req;
};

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

static void rpc_pending_clear(RpcPending *p) {
	if (p == NULL) {
		return;
	}
	if (p.req != NULL) {
		json_free(p.req);
		p.req = NULL;
	}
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

static RpcPending *rpc_pending_alloc(uint64_t id, int conn, [[retains]] JsonValue *req) {
	int i = 0;
	for (; i < RpcMaxPending; i++) {
		if (!g_pending[i].used) {
			g_pending[i].used = true;
			g_pending[i].rpc_id = id;
			g_pending[i].conn = conn;
			g_pending[i].req = req;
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

static bool rpc_write_frame(int idx, const char *json_text) {
	char hdr[64] = {0};
	if (json_text == NULL) {
		return false;
	}
	{
	size_t n = strlen(json_text);
	int hn = snprintf(hdr, sizeof(hdr), "Content-Length: %zu\r\n\r\n", n);
	if (hn <= 0 || hn >= (int)sizeof(hdr)) {
		return false;
	}
	if (!rpc_write_raw(idx, ranged(hdr, hn))) {
		return false;
	}
	return rpc_write_raw(idx, ranged(json_text, n));
	}
}

[[provides]] static JsonValue *rpc_clone_json(const JsonValue *v) {
	if (v == NULL) {
		return NULL;
	}
	{
		char *s = json_stringify(v);
		JsonError err = {0};
		if (s == NULL) {
			return NULL;
		}
		{
			JsonValue *out = json_parse(s, &err);
			free(s);
			return out;
		}
	}
}

static bool rpc_send_obj(int idx, JsonValue *obj) {
	if (obj == NULL) {
		return false;
	}
	{
		char *s = json_stringify(obj);
		if (s == NULL) {
			return false;
		}
		{
			bool ok = rpc_write_frame(idx, s);
			free(s);
			return ok;
		}
	}
}

static void rpc_reply_result(int idx, const JsonValue *id, [[retains]] JsonValue *result) {
	JsonValue *obj = json_new_object();
	JsonValue *ver = json_new_string("2.0");
	if (obj == NULL || ver == NULL) {
		if (obj != NULL) {
			json_free(obj);
		}
		if (ver != NULL) {
			json_free(ver);
		}
		if (result != NULL) {
			json_free(result);
		}
		return;
	}
	json_object_set(obj, "jsonrpc", ver);
	if (id != NULL) {
		JsonValue *idc = rpc_clone_json(id);
		if (idc != NULL) {
			json_object_set(obj, "id", idc);
		} else {
			json_object_set(obj, "id", json_new_null());
		}
	} else {
		json_object_set(obj, "id", json_new_null());
	}
	if (result == NULL) {
		result = json_new_null();
	}
	json_object_set(obj, "result", result);
	(void)rpc_send_obj(idx, obj);
	json_free(obj);
}

static void rpc_reply_error(int idx, const JsonValue *id, int code, const char *message) {
	JsonValue *obj = json_new_object();
	JsonValue *err = json_new_object();
	JsonValue *ver = json_new_string("2.0");
	JsonValue *msg = json_new_string(message != NULL ? message : "error");
	JsonValue *codev = json_new_number(code);
	if (obj == NULL || err == NULL || ver == NULL || msg == NULL || codev == NULL) {
		if (obj != NULL) {
			json_free(obj);
		}
		if (err != NULL) {
			json_free(err);
		}
		if (ver != NULL) {
			json_free(ver);
		}
		if (msg != NULL) {
			json_free(msg);
		}
		if (codev != NULL) {
			json_free(codev);
		}
		return;
	}
	json_object_set(err, "code", codev);
	json_object_set(err, "message", msg);
	json_object_set(obj, "jsonrpc", ver);
	if (id != NULL) {
		JsonValue *idc = rpc_clone_json(id);
		if (idc != NULL) {
			json_object_set(obj, "id", idc);
		} else {
			json_object_set(obj, "id", json_new_null());
		}
	} else {
		json_object_set(obj, "id", json_new_null());
	}
	json_object_set(obj, "error", err);
	(void)rpc_send_obj(idx, obj);
	json_free(obj);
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
				char oldbuf[512] = {0};
				auto (nr, ok) = rf.read(ranged(oldbuf, sizeof(oldbuf) - 1));
				if (ok && nr > 0) {
					JsonError err = {0};
					JsonValue *prev = json_parse_n(oldbuf, (size_t)nr, &err);
					if (prev != NULL) {
						const JsonValue *pidv = json_object_get(prev, "pid");
						double pd = 0;
						if (pidv != NULL && json_number_value(pidv, &pd)) {
							pid_t op = (pid_t)pd;
							if (op != g_pid && rpc_pid_alive(op)) {
								json_free(prev);
								return false;
							}
						}
						json_free(prev);
					}
				}
				(void)fs_remove(ranged(pathbuf, n));
			}
		}
		{
			JsonValue *obj = json_new_object();
			if (obj == NULL) {
				return false;
			}
			json_object_set(obj, "pid", json_new_number(g_pid));
			{
				const char[..] ver = rpc_app_version;
				char vbuf[32] = {0};
				size_t vn = len(ver);
				while (vn > 0 && (ver[vn - 1] == '\n' || ver[vn - 1] == '\r')) {
					vn--;
				}
				snprintf(vbuf, sizeof(vbuf), "%.*s", (int)vn, ptr(ver));
				json_object_set(obj, "version", json_new_string(vbuf));
			}
			json_object_set(obj, "token", json_new_string(g_token));
			json_object_set(obj, "transport", json_new_string("tcp"));
			json_object_set(obj, "address", json_new_string(g_address));
			{
			char *text = json_stringify(obj);
			json_free(obj);
			if (text == NULL) {
				return false;
			}
			{
				auto (w, wok) = writer_open(ranged(pathbuf, n),
					OpenWrite | OpenCreate | OpenTrunc, 0);
				if (!wok) {
					free(text);
					return false;
				}
				{
					auto (nw, ok) = w.write(ranged(text, strlen(text)));
					(void)nw;
					w.close();
					free(text);
					if (!ok) {
						return false;
					}
				}
			}
			cstr_write(g_discovery_path, ranged(pathbuf, n));
			return true;
			}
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

[[provides]] static JsonValue *rpc_caps_result() {
	JsonValue *obj = json_new_object();
	JsonValue *methods = json_new_array();
	const char *names[] = {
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
	int i = 0;
	if (obj == NULL || methods == NULL) {
		if (obj != NULL) {
			json_free(obj);
		}
		if (methods != NULL) {
			json_free(methods);
		}
		return NULL;
	}
	{
		const char[..] ver = rpc_app_version;
		char vbuf[32] = {0};
		size_t vn = len(ver);
		while (vn > 0 && (ver[vn - 1] == '\n' || ver[vn - 1] == '\r')) {
			vn--;
		}
		snprintf(vbuf, sizeof(vbuf), "%.*s", (int)vn, ptr(ver));
		json_object_set(obj, "version", json_new_string(vbuf));
	}
	for (; names[i] != NULL; i++) {
		json_array_append(methods, json_new_string(names[i]));
	}
	json_object_set(obj, "methods", methods);
	json_object_set(obj, "transport", json_new_string("tcp"));
	return obj;
}

static bool rpc_token_match(const JsonValue *params) {
	if (params == NULL) {
		return false;
	}
	{
		const JsonValue *tok = json_object_get(params, "token");
		if (tok == NULL) {
			return false;
		}
		{
		const char *s = json_string_value(tok);
		if (s == NULL) {
			return false;
		}
		return strcmp(s, g_token) == 0;
		}
	}
}

static void rpc_handle_request(int conn_idx, [[retains]] JsonValue *req) {
	if (conn_idx < 0 || conn_idx >= RpcMaxConns || req == NULL) {
		if (req != NULL) {
			json_free(req);
		}
		return;
	}
	if (!g_conns[conn_idx].open) {
		json_free(req);
		return;
	}
	if (json_type(req) != JSON_OBJECT) {
		rpc_reply_error(conn_idx, NULL, -32600, "Invalid Request");
		json_free(req);
		return;
	}
	{
		const JsonValue *id = json_object_get(req, "id");
		bool has_id = id != NULL && json_type(id) != JSON_NULL;
		const JsonValue *method_v = json_object_get(req, "method");
		const JsonValue *params = json_object_get(req, "params");

		if (method_v == NULL || json_type(method_v) != JSON_STRING) {
			if (has_id) {
				rpc_reply_error(conn_idx, id, -32600, "Invalid Request");
			}
			json_free(req);
			return;
		}
		{
		const char *method = json_string_value(method_v);

		if (strcmp(method, "initialize") == 0) {
			if (!rpc_token_match(params)) {
				if (has_id) {
					rpc_reply_error(conn_idx, id, -32001, "unauthorized");
				}
				json_free(req);
				rpc_conn_reset_at(conn_idx);
				return;
			}
			g_conns[conn_idx].authed = true;
			if (has_id) {
				rpc_reply_result(conn_idx, id, rpc_caps_result());
			}
			json_free(req);
			return;
		}

		if (!g_conns[conn_idx].authed) {
			if (has_id) {
				rpc_reply_error(conn_idx, id, -32001, "unauthorized");
			}
			json_free(req);
			return;
		}

		if (strcmp(method, "capabilities") == 0) {
			if (has_id) {
				rpc_reply_result(conn_idx, id, rpc_caps_result());
			}
			json_free(req);
			return;
		}

		if (strcmp(method, "command.run") == 0) {
			bool f = false;
			int narg = 1;
			if (!has_id) {
				json_free(req);
				return;
			}
			if (params == NULL || json_type(params) != JSON_OBJECT) {
				rpc_reply_error(conn_idx, id, -32602, "Invalid params");
				json_free(req);
				return;
			}
			{
			const JsonValue *name_v = json_object_get(params, "name");
			if (name_v == NULL || json_type(name_v) != JSON_STRING) {
				rpc_reply_error(conn_idx, id, -32602, "Invalid params");
				json_free(req);
				return;
			}
			{
			const char *name = json_string_value(name_v);
			{
				const JsonValue *fv = json_object_get(params, "f");
				if (fv != NULL && json_type(fv) == JSON_BOOL) {
					(void)json_bool_value(fv, &f);
				}
			}
			{
				const JsonValue *nv = json_object_get(params, "n");
				double nd = 0;
				if (nv != NULL && json_number_value(nv, &nd)) {
					narg = (int)nd;
					if (narg < 1) {
						narg = 1;
					}
				}
			}
			{
			uint64_t rid = g_next_rpc_id++;
			if (rid == 0) {
				rid = g_next_rpc_id++;
			}
			if (rpc_pending_alloc(rid, conn_idx, req) == NULL) {
				rpc_reply_error(conn_idx, id, -32000, "too many pending requests");
				json_free(req);
				return;
			}
			if (!event_enqueue(event_command(name, f, narg, rid))) {
				RpcPending *pend = rpc_pending_find(rid);
				rpc_reply_error(conn_idx, id, -32000, "event queue full");
				if (pend != NULL) {
					rpc_pending_clear(pend);
				}
				return;
			}
			return;
			}
			}
			}
		}

		if (strcmp(method, "prompt.reply") == 0) {
			const char *value = NULL;
			bool has_yes = false;
			bool yes = false;
			bool cancelled = false;
			double pid_d = 0;
			if (!has_id) {
				json_free(req);
				return;
			}
			if (params == NULL || json_type(params) != JSON_OBJECT) {
				rpc_reply_error(conn_idx, id, -32602, "Invalid params");
				json_free(req);
				return;
			}
			{
				const JsonValue *idv = json_object_get(params, "id");
				if (idv == NULL || !json_number_value(idv, &pid_d) || pid_d < 1) {
					rpc_reply_error(conn_idx, id, -32602, "Invalid params");
					json_free(req);
					return;
				}
			}
			{
			uint64_t prompt_id = (uint64_t)pid_d;
			RpcPrompt *sess = rpc_prompt_find(prompt_id);
			if (sess == NULL || sess.conn != conn_idx) {
				rpc_reply_error(conn_idx, id, -32000, "unknown prompt");
				json_free(req);
				return;
			}
			{
				const JsonValue *cv = json_object_get(params, "cancelled");
				if (cv != NULL && json_type(cv) == JSON_BOOL) {
					(void)json_bool_value(cv, &cancelled);
				}
			}
			{
				const JsonValue *yv = json_object_get(params, "yes");
				if (yv != NULL && json_type(yv) == JSON_BOOL) {
					has_yes = true;
					(void)json_bool_value(yv, &yes);
				}
			}
			{
				const JsonValue *vv = json_object_get(params, "value");
				if (vv == NULL) {
					vv = json_object_get(params, "text");
				}
				if (vv == NULL) {
					vv = json_object_get(params, "path");
				}
				if (vv != NULL && json_type(vv) == JSON_STRING) {
					value = json_string_value(vv);
				}
			}
			{
			uint64_t rid = g_next_rpc_id++;
			if (rid == 0) {
				rid = g_next_rpc_id++;
			}
			if (rpc_pending_alloc(rid, conn_idx, req) == NULL) {
				rpc_reply_error(conn_idx, id, -32000, "too many pending requests");
				json_free(req);
				return;
			}
			if (!event_enqueue(event_prompt_reply(prompt_id, rid, value, has_yes, yes, cancelled))) {
				RpcPending *pend = rpc_pending_find(rid);
				rpc_reply_error(conn_idx, id, -32000, "event queue full");
				if (pend != NULL) {
					rpc_pending_clear(pend);
				}
				return;
			}
			}
			return;
			}
		}

		if (strcmp(method, "command.list") == 0 ||
			strcmp(method, "buffer.list") == 0 ||
			strcmp(method, "buffer.current") == 0 ||
			strcmp(method, "buffer.get") == 0) {
			const char *err = NULL;
			if (!has_id) {
				json_free(req);
				return;
			}
			if (g_hook == NULL) {
				rpc_reply_error(conn_idx, id, -32603, "hooks not registered");
				json_free(req);
				return;
			}
			{
			JsonValue *result = g_hook(method, params, &err);
			if (result == NULL) {
				rpc_reply_error(conn_idx, id, -32000, err != NULL ? err : "error");
			} else {
				rpc_reply_result(conn_idx, id, result);
			}
			}
			json_free(req);
			return;
		}

		if (has_id) {
			rpc_reply_error(conn_idx, id, -32601, "Method not found");
		}
		json_free(req);
		}
	}
}

const JsonValue *rpc_pending_params(uint64_t rpc_id) {
	RpcPending *pend = rpc_pending_find(rpc_id);
	if (pend == NULL || pend.req == NULL) {
		return NULL;
	}
	return json_object_get(pend.req, "params");
}

bool rpc_pending_interactive(uint64_t rpc_id) {
	const JsonValue *params = rpc_pending_params(rpc_id);
	bool interactive = false;
	if (params == NULL || json_type(params) != JSON_OBJECT) {
		return false;
	}
	{
		const JsonValue *iv = json_object_get(params, "interactive");
		if (iv == NULL || json_type(iv) != JSON_BOOL) {
			return false;
		}
		(void)json_bool_value(iv, &interactive);
		return interactive;
	}
}

const JsonValue *rpc_pending_args(uint64_t rpc_id) {
	const JsonValue *params = rpc_pending_params(rpc_id);
	if (params == NULL || json_type(params) != JSON_OBJECT) {
		return NULL;
	}
	{
		const JsonValue *args = json_object_get(params, "args");
		if (args == NULL || json_type(args) != JSON_OBJECT) {
			return NULL;
		}
		return args;
	}
}

void rpc_complete(uint64_t rpc_id, bool ok, const char *error_message) {
	if (rpc_id == 0) {
		return;
	}
	{
	RpcPending *pend = rpc_pending_find(rpc_id);
	if (pend == NULL) {
		return;
	}
	if (pend.conn < 0 || pend.conn >= RpcMaxConns || !g_conns[pend.conn].open) {
		rpc_pending_clear(pend);
		return;
	}
	{
		const JsonValue *id = pend.req != NULL ? json_object_get(pend.req, "id") : NULL;
		if (!ok) {
			rpc_reply_error(pend.conn, id, -32002,
				error_message != NULL ? error_message : "command failed");
			rpc_pending_clear(pend);
			return;
		}
		{
			JsonValue *result = json_new_object();
			if (result == NULL) {
				rpc_reply_error(pend.conn, id, -32603, "out of memory");
				rpc_pending_clear(pend);
				return;
			}
			json_object_set(result, "ok", json_new_bool(true));
			rpc_reply_result(pend.conn, id, result);
			rpc_pending_clear(pend);
		}
	}
	}
}

void rpc_complete_result(uint64_t rpc_id, [[retains]] JsonValue *result) {
	if (rpc_id == 0) {
		if (result != NULL) {
			json_free(result);
		}
		return;
	}
	{
		RpcPending *pend = rpc_pending_find(rpc_id);
		if (pend == NULL) {
			if (result != NULL) {
				json_free(result);
			}
			return;
		}
		if (pend.conn < 0 || pend.conn >= RpcMaxConns || !g_conns[pend.conn].open) {
			if (result != NULL) {
				json_free(result);
			}
			rpc_pending_clear(pend);
			return;
		}
		{
			const JsonValue *id = pend.req != NULL ? json_object_get(pend.req, "id") : NULL;
			rpc_reply_result(pend.conn, id, result);
			rpc_pending_clear(pend);
		}
	}
}

uint64_t rpc_offer_prompt(uint64_t rpc_id, const char *kind, const char *message) {
	if (rpc_id == 0) {
		return 0;
	}
	{
		RpcPending *pend = rpc_pending_find(rpc_id);
		if (pend == NULL) {
			return 0;
		}
		if (pend.conn < 0 || pend.conn >= RpcMaxConns || !g_conns[pend.conn].open) {
			rpc_pending_clear(pend);
			return 0;
		}
		{
			uint64_t prompt_id = g_next_prompt_id++;
			if (prompt_id == 0) {
				prompt_id = g_next_prompt_id++;
			}
			if (rpc_prompt_alloc(prompt_id, pend.conn) == NULL) {
				rpc_reply_error(pend.conn,
					pend.req != NULL ? json_object_get(pend.req, "id") : NULL,
					-32000, "too many prompts");
				rpc_pending_clear(pend);
				return 0;
			}
			{
				JsonValue *result = json_new_object();
				JsonValue *prompt = json_new_object();
				if (result == NULL || prompt == NULL) {
					if (result != NULL) {
						json_free(result);
					}
					if (prompt != NULL) {
						json_free(prompt);
					}
					rpc_prompt_clear(rpc_prompt_find(prompt_id));
					rpc_reply_error(pend.conn,
						pend.req != NULL ? json_object_get(pend.req, "id") : NULL,
						-32603, "out of memory");
					rpc_pending_clear(pend);
					return 0;
				}
				json_object_set(prompt, "id", json_new_number(prompt_id));
				json_object_set(prompt, "kind", json_new_string(kind != NULL ? kind : "string"));
				json_object_set(prompt, "message", json_new_string(message != NULL ? message : ""));
				json_object_set(result, "status", json_new_string("prompt"));
				json_object_set(result, "prompt", prompt);
				{
					const JsonValue *id = pend.req != NULL ? json_object_get(pend.req, "id") : NULL;
					rpc_reply_result(pend.conn, id, result);
					rpc_pending_clear(pend);
				}
				return prompt_id;
			}
		}
	}
}

void rpc_prompt_close(uint64_t prompt_id) {
	RpcPrompt *p = rpc_prompt_find(prompt_id);
	if (p != NULL) {
		rpc_prompt_clear(p);
	}
}

bool rpc_prompt_active(uint64_t prompt_id) {
	return rpc_prompt_find(prompt_id) != NULL;
}

static void rpc_process_conn(int idx) {
	char chunk[4096] = {0};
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
		JsonError err = {0};
		JsonValue *req = NULL;
		if (!ready) {
			break;
		}
		req = json_parse_n(ptr(body), len(body), &err);
		rpc_buf_consume(idx, total);
		if (req == NULL) {
			rpc_reply_error(idx, NULL, -32700, "Parse error");
			continue;
		}
		rpc_handle_request(idx, req);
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
