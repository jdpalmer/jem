// runtime_rpc_test — editor-side RPC: args-first + interactive via pump.
import "runtime";
import "rpc";
import "event";
import "buffer";
import "window";
import "display";
import "json";
import "net";
import "fs";
import "os";
import "str";
import "search";

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <unistd.h>

static int g_fail;
static Window *g_win;
static File g_cli;
static bool g_cli_open;
static bool g_rpc_up;
static bool g_cmds_inited;

static void check(bool ok, const char *msg) {
	if (!ok) {
		fprintf(stderr, "FAIL: %s\n", msg);
		g_fail++;
	}
}

static void cli_close() {
	if (g_cli_open) {
		g_cli.close();
		g_cli_open = false;
	}
}

static void clear_listeners() {
	while (g_app.listener_top > 0) {
		pop_listener();
	}
}

static void editor_setup(const char *text) {
	memset(&g_app, 0, sizeof(g_app));
	g_app.running = true;
	vars_init();
	buffer_list_init();
	if (!g_cmds_inited) {
		init_commands();
		g_cmds_inited = true;
	}
	clear_listeners();
	{
		Buffer *buf = buffer_current();
		check(buf != NULL, "scratch exists");
		if (text != NULL) {
			check(buf.load_bytes(text, strlen(text), EModeLF), "load text");
		}
	}
	if (g_win == NULL) {
		g_win = window_create();
		check(g_win != NULL, "window_create");
		window_select(g_win);
	} else {
		memset(&window_active, 0, sizeof(window_active));
		window_active.windows[0] = g_win;
		window_active.count = 1;
		g_win.buffer = buffer_current();
		g_win.cursor.line = 1;
		g_win.cursor.offset = 0;
		window_select(g_win);
	}
}

static JsonValue* parse_obj([[region]] Pool* p, const char* src) {
	auto (v, err) = json_parse(p, str_from_cstr(src));
	if (err.code != JsonOk) {
		fprintf(stderr, "parse fail\n");
		return NULL;
	}
	return v;
}

static void test_args_direct() {
	pool rpc_pool {
	char dir[512] = {0};
	char path[512] = {0};

	fprintf(stderr, "runtime_rpc_test: args_direct\n");
	editor_setup("aaa bbb aaa\nline2\n");

	{
		JsonValue *args = parse_obj(&rpc_pool, "{\"text\":\"bbb\"}");
		const char *err = NULL;
		Location loc = { .line = 1, .offset = 0 };
		window_current().set_cursor(loc);
		(void)runtime_rpc_try_args("search-forward", args, &err);
		check(err == NULL, "search-forward ok");
		check(window_current().cursor.offset == 7, "search landed");
		/* pool-backed */
	}

	{
		JsonValue *args = parse_obj(&rpc_pool, "{\"line\":2}");
		const char *err = NULL;
		check(args != NULL, "parse goto args");
		(void)runtime_rpc_try_args("goto-line", args, &err);
		check(err == NULL, "goto-line ok");
		check(window_current() != NULL && window_current().cursor.line == 2, "goto line 2");
		/* pool-backed */
	}

	{
		JsonValue *args = parse_obj(&rpc_pool, "{\"name\":\"fill-column\",\"value\":\"77\"}");
		const char *err = NULL;
		(void)runtime_rpc_try_args("set-variable", args, &err);
		check(err == NULL, "set-variable ok");
		check(vars_get_named("fill-column") == 77, "fill-column 77");
		/* pool-backed */
	}

	{
		JsonValue *args = parse_obj(&rpc_pool, "{\"name\":\"fill-column\",\"value\":\"nope\"}");
		const char *err = NULL;
		(void)runtime_rpc_try_args("set-variable", args, &err);
		check(err != NULL && strstr(err, "set-variable") != NULL, "set-variable bad");
		/* pool-backed */
	}

	{
		JsonValue *args = parse_obj(&rpc_pool, "{}");
		const char *err = NULL;
		(void)runtime_rpc_try_args("find-file", args, &err);
		check(err != NULL && strstr(err, "missing_arg:path") != NULL, "find-file missing");
		/* pool-backed */
	}

	{
		JsonValue *args = parse_obj(&rpc_pool, "{\"yes\":true}");
		const char *err = NULL;
		(void)runtime_rpc_try_args("kill-buffer", args, &err);
		check(err != NULL && strstr(err, "scratch") != NULL, "kill scratch rejected");
		/* pool-backed */
	}

	pool p {
		auto (d, ok) = fs_mkdir_temp(&p, "", "jem-rpc-");
		check(ok && len(d) > 0 && len(d) < sizeof(dir), "tmpdir");
		snprintf(dir, sizeof(dir), "%.*s", (int)len(d), ptr(d));
	}
	snprintf(path, sizeof(path), "%s/rpc-visit.txt", dir);
	{
		auto (w, wok) = writer_open(ranged(path, strlen(path)), OpenWrite | OpenCreate | OpenTrunc, 0);
		check(wok, "write visit file");
		(void)w.write("visited\n");
		w.close();
	}
	{
		char json[512] = {0};
		const char *err = NULL;
		snprintf(json, sizeof(json), "{\"path\":\"%s\"}", path);
		{
		JsonValue *args = parse_obj(&rpc_pool, json);
		(void)runtime_rpc_try_args("find-file", args, &err);
		check(err == NULL, "find-file args");
		{
			Buffer *cur = buffer_current();
			char pathchk[4096] = {0};
			check(cur != NULL, "visited current");
			if (cur != NULL) {
				snprintf(pathchk, sizeof(pathchk), "%.*s",
					(int)len(cur.file_name), ptr(cur.file_name));
				check(strstr(pathchk, "rpc-visit.txt") != NULL, "visited buffer");
			}
		}
		/* pool-backed */
		}
	}

	{
		const char *err = NULL;
		JsonValue *args = parse_obj(&rpc_pool, "{\"name\":\"*scratch*\"}");
		(void)runtime_rpc_try_args("switch-to-buffer", args, &err);
		if (err != NULL) {
			fprintf(stderr, "switch scratch err=%s\n", err);
		}
		check(err == NULL, "switch *scratch* args");
		check(buffer_current() != NULL && buffer_current().is_scratch(), "on *scratch*");
		/* pool-backed */
		/* back to visited file for later delete */
		{
			Buffer *visit = buffer_find_by_name("rpc-visit.txt");
			check(visit != NULL, "visit listed after switch");
			window_switch_buffer(visit);
		}
	}

	{
		Buffer *other = buffer_new();
		check(other != NULL, "other buf");
		other.set_name("victim");
		check(buffer_list_add(other), "add victim");
		{
			JsonValue *args = parse_obj(&rpc_pool, "{\"name\":\"victim\"}");
			const char *err = NULL;
			(void)runtime_rpc_try_args("kill-buffer", args, &err);
			check(err != NULL && strstr(err, "missing_arg:yes") != NULL, "kill needs yes");
			/* pool-backed */
		}
		{
			JsonValue *args = parse_obj(&rpc_pool, "{\"name\":\"victim\",\"yes\":true}");
			const char *err = NULL;
			(void)runtime_rpc_try_args("kill-buffer", args, &err);
			check(err == NULL, "kill with yes");
			check(buffer_find_by_name("victim") == NULL, "victim gone");
			/* pool-backed */
		}
	}

	{
		Buffer *visit = buffer_find_by_name("rpc-visit.txt");
		Buffer *keeper = buffer_new();
		const char *err = NULL;
		check(visit != NULL, "visit still listed");
		check(keeper != NULL, "keeper");
		keeper.set_name("keeper");
		check(buffer_list_add(keeper), "add keeper");
		window_switch_buffer(visit);
		{
			JsonValue *args = parse_obj(&rpc_pool, "{\"yes\":true}");
			(void)runtime_rpc_try_args("delete-this-file", args, &err);
			if (err != NULL) {
				fprintf(stderr, "delete err=%s\n", err);
			}
			check(err == NULL, "delete-this-file");
			{
				auto (info, ok) = fs_stat(ranged(path, strlen(path)));
				(void)info;
				check(!ok, "file removed");
			}
			/* pool-backed */
		}
	}
	}
}

static bool write_frame(const char *json) {
	char hdr[64] = {0};
	size_t n = strlen(json);
	int hn = snprintf(hdr, sizeof(hdr), "Content-Length: %zu\r\n\r\n", n);
	if (hn <= 0 || !g_cli_open) {
		return false;
	}
	{
		auto (nw, ok) = g_cli.write(ranged(hdr, hn));
		if (!ok || nw != hn) {
			return false;
		}
	}
	{
		auto (nw, ok) = g_cli.write(ranged(json, n));
		return ok && nw == (int64_t)n;
	}
}

static char *read_frame() {
	char buf[8192] = {0};
	size_t got = 0;
	int spins = 0;
	if (!g_cli_open) {
		return NULL;
	}
	for (; spins < 80; spins++) {
		Poll pol = {0};
		pol.init();
		(void)pol.add_file(&g_cli, PollIn);
		{
			auto (ready, ok) = pol.wait(50);
			pol.close();
			if (!ok || ready <= 0) {
				runtime_rpc_pump();
				continue;
			}
		}
		{
			auto (nr, ok) = g_cli.read(ranged(buf + got, sizeof(buf) - got - 1));
			if (!ok) {
				return NULL;
			}
			if (nr == 0) {
				return NULL;
			}
			got += (size_t)nr;
			buf[got] = 0;
		}
		{
			size_t body_off = 0;
			size_t clen = 0;
			size_t i = 0;
			bool found = false;
			for (; i + 3 < got; i++) {
				if (buf[i] == '\r' && buf[i + 1] == '\n' &&
					buf[i + 2] == '\r' && buf[i + 3] == '\n') {
					body_off = i + 4;
					found = true;
					break;
				}
			}
			if (!found) {
				continue;
			}
			i = 0;
			while (i + 15 < body_off) {
				const char[..] line = ranged(buf + i, body_off - i);
				if (line.starts_with("Content-Length:") ||
					line.starts_with("content-length:")) {
					size_t num = i + 15;
					while (num < body_off && (buf[num] == ' ' || buf[num] == '\t')) {
						num++;
					}
					clen = 0;
					while (num < body_off && buf[num] >= '0' && buf[num] <= '9') {
						clen = clen * 10 + (size_t)(buf[num] - '0');
						num++;
					}
					break;
				}
				while (i + 1 < body_off && !(buf[i] == '\r' && buf[i + 1] == '\n')) {
					i++;
				}
				if (i + 2 >= body_off) {
					break;
				}
				i += 2;
			}
			if (got < body_off + clen) {
				continue;
			}
			{
				char *out = malloc(clen + 1);
				if (out == NULL) {
					return NULL;
				}
				memcpy(out, buf + body_off, clen);
				{
					char[..] o = ranged(out, clen + 1);
					o[clen] = 0;
				}
				return out;
			}
		}
	}
	return NULL;
}

static void rpc_session_begin() {
	editor_setup("hello\nworld\n");
	cli_close();
	if (g_rpc_up) {
		rpc_shutdown();
		g_rpc_up = false;
	}
	check(rpc_init("127.0.0.1:0", "runtime-rpc-test", "tok-rt-1"), "rpc_init");
	runtime_rpc_install_hooks();
	g_rpc_up = true;
	{
		const char *addr = rpc_bound_address();
		auto (c, cok) = net_dial("tcp", ranged(addr, strlen(addr)));
		check(cok, "dial");
		if (!cok) {
			return;
		}
		g_cli = c;
		g_cli_open = true;
	}
	runtime_rpc_pump();
	os_sleep_ms(10);
	runtime_rpc_pump();
	{
		char req[256] = {0};
		snprintf(req, sizeof(req),
			"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"token\":\"%s\"}}",
			rpc_get_token());
		check(write_frame(req), "write init");
		runtime_rpc_pump();
		{
			char *resp = read_frame();
			check(resp != NULL, "init resp");
			if (resp != NULL) {
				check(strstr(resp, "command.run") != NULL, "caps has run");
				check(strstr(resp, "prompt.reply") != NULL, "caps has prompt.reply");
				free(resp);
			}
		}
	}
}

static void rpc_session_end() {
	cli_close();
	clear_listeners();
	if (g_rpc_up) {
		rpc_shutdown();
		g_rpc_up = false;
	}
}

static int64_t parse_json_id_after(const char *resp) {
	int64_t id = 0;
	if (resp == NULL) {
		return 0;
	}
	{
		const char *idkey = strstr(resp, "\"id\":");
		if (idkey == NULL) {
			return 0;
		}
		idkey += 5;
		while (*idkey == ' ') {
			idkey++;
		}
		while (*idkey >= '0' && *idkey <= '9') {
			id = id * 10 + (*idkey - '0');
			idkey++;
		}
		return id;
	}
}

static char *rpc_call(int id, const char *method, const char *params_json) {
	char req[1024] = {0};
	snprintf(req, sizeof(req),
		"{\"jsonrpc\":\"2.0\",\"id\":%d,\"method\":\"%s\",\"params\":%s}",
		id, method, params_json != NULL ? params_json : "{}");
	check(write_frame(req), "write call");
	runtime_rpc_pump();
	os_sleep_ms(10);
	runtime_rpc_pump();
	return read_frame();
}

static void test_tcp_args_and_queries() {
	char dir[512] = {0};
	char path[512] = {0};
	char params[640] = {0};

	fprintf(stderr, "runtime_rpc_test: tcp_args\n");
	rpc_session_begin();

	{
		char *resp = rpc_call(2, "command.list", "{}");
		check(resp != NULL, "list resp");
		if (resp != NULL) {
			check(strstr(resp, "find-file") != NULL, "list has find-file");
			check(strstr(resp, "forward-char") != NULL, "list has forward-char");
			free(resp);
		}
	}

	pool p {
		auto (d, ok) = fs_mkdir_temp(&p, "", "jem-rpc-tcp-");
		check(ok && len(d) > 0, "tmpdir tcp");
		snprintf(dir, sizeof(dir), "%.*s", (int)len(d), ptr(d));
	}
	snprintf(path, sizeof(path), "%s/tcp-a.txt", dir);
	{
		auto (w, wok) = writer_open(ranged(path, strlen(path)), OpenWrite | OpenCreate | OpenTrunc, 0);
		check(wok, "write tcp-a");
		(void)w.write("alpha\nbeta\n");
		w.close();
	}
	snprintf(params, sizeof(params),
		"{\"name\":\"find-file\",\"args\":{\"path\":\"%s\"}}", path);
	{
		char *resp = rpc_call(3, "command.run", params);
		check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "find-file tcp ok");
		free(resp);
	}
	{
		char *resp = rpc_call(4, "buffer.current", "{}");
		check(resp != NULL && strstr(resp, "tcp-a.txt") != NULL, "current is tcp-a");
		free(resp);
	}
	{
		char *resp = rpc_call(5, "command.run",
			"{\"name\":\"goto-line\",\"args\":{\"line\":2}}");
		check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "goto-line tcp");
		free(resp);
		check(window_current().cursor.line == 2, "cursor line 2");
	}
	{
		char *resp = rpc_call(6, "command.run",
			"{\"name\":\"set-variable\",\"args\":{\"name\":\"fill-column\",\"value\":\"66\"}}");
		check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "set-variable tcp");
		free(resp);
		check(vars_get_named("fill-column") == 66, "fill-column 66");
	}
	{
		char *resp = rpc_call(7, "command.run", "{\"name\":\"find-file\"}");
		check(resp != NULL && strstr(resp, "needs_prompt") != NULL, "bare find-file needs_prompt");
		free(resp);
		check(g_app.listener_top == 0, "listeners cleared after needs_prompt");
	}
	{
		char *resp = rpc_call(8, "command.run",
			"{\"name\":\"search-forward\",\"args\":{\"text\":\"beta\"}}");
		check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "search tcp");
		free(resp);
	}
	{
		char *resp = rpc_call(9, "buffer.list", "{}");
		check(resp != NULL && strstr(resp, "tcp-a.txt") != NULL, "list has tcp-a");
		free(resp);
	}
	{
		char *resp = rpc_call(15, "command.run",
			"{\"name\":\"switch-to-buffer\",\"args\":{\"name\":\"*scratch*\"}}");
		if (resp != NULL) {
			fprintf(stderr, "switch scratch resp=%s\n", resp);
		}
		check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "switch *scratch* tcp");
		free(resp);
		check(buffer_current() != NULL && buffer_current().is_scratch(), "tcp on scratch");
	}
	{
		char *resp = rpc_call(16, "command.run",
			"{\"name\":\"switch-to-buffer\",\"args\":{\"name\":\"tcp-a.txt\"}}");
		check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "switch tcp-a");
		free(resp);
	}
	{
		char *resp = rpc_call(17, "buffer.current", "{}");
		check(resp != NULL && strstr(resp, "tcp-a.txt") != NULL, "current tcp-a after switch");
		free(resp);
	}
	/* write-file overwrite confirm via args */
	{
		Buffer *buf = buffer_current();
		check(buf != NULL, "buf for overwrite");
		buf.file_mtime_ns = 1;
		{
			auto (w, wok) = writer_open(ranged(path, strlen(path)), OpenWrite | OpenCreate | OpenTrunc, 0);
			check(wok, "touch tcp-a for mtime");
			(void)w.write("alpha\nbeta\nchanged\n");
			w.close();
		}
		snprintf(params, sizeof(params),
			"{\"name\":\"write-file\",\"args\":{\"path\":\"%s\"}}", path);
		{
			char *resp = rpc_call(18, "command.run", params);
			check(resp != NULL && strstr(resp, "needs_confirm:overwrite") != NULL,
				"write-file needs confirm");
			free(resp);
		}
		snprintf(params, sizeof(params),
			"{\"name\":\"write-file\",\"args\":{\"path\":\"%s\",\"yes\":true}}", path);
		{
			char *resp = rpc_call(19, "command.run", params);
			check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "write-file with yes");
			free(resp);
		}
	}

	rpc_session_end();
}

static void test_tcp_interactive() {
	char dir[512] = {0};
	char path[512] = {0};
	int64_t prompt_id = 0;

	fprintf(stderr, "runtime_rpc_test: tcp_interactive\n");
	rpc_session_begin();

	pool p {
		auto (d, ok) = fs_mkdir_temp(&p, "", "jem-rpc-int-");
		check(ok && len(d) > 0, "tmpdir int");
		snprintf(dir, sizeof(dir), "%.*s", (int)len(d), ptr(d));
	}
	snprintf(path, sizeof(path), "%s/via-prompt.txt", dir);
	{
		auto (w, wok) = writer_open(ranged(path, strlen(path)), OpenWrite | OpenCreate | OpenTrunc, 0);
		check(wok, "write via-prompt");
		(void)w.write("prompted\n");
		w.close();
	}

	{
		char *resp = rpc_call(10, "command.run",
			"{\"name\":\"find-file\",\"interactive\":true}");
		check(resp != NULL, "interactive resp");
		if (resp != NULL) {
			check(strstr(resp, "\"status\":\"prompt\"") != NULL ||
				strstr(resp, "\"status\": \"prompt\"") != NULL,
				"status prompt");
			check(strstr(resp, "filename") != NULL, "kind filename");
			prompt_id = parse_json_id_after(strstr(resp, "\"prompt\""));
			check(prompt_id > 0, "prompt id");
			free(resp);
		}
	}
	check(g_app.listener_top > 0, "listener kept for interactive");

	{
		char req[768] = {0};
		snprintf(req, sizeof(req),
			"{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"prompt.reply\","
			"\"params\":{\"id\":%lld,\"value\":\"%s\"}}",
			prompt_id, path);
		check(write_frame(req), "write prompt.reply");
		runtime_rpc_pump();
		os_sleep_ms(10);
		runtime_rpc_pump();
		{
			char *resp = read_frame();
			check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "prompt.reply ok");
			free(resp);
		}
	}
	{
		char *resp = rpc_call(12, "buffer.current", "{}");
		check(resp != NULL && strstr(resp, "via-prompt.txt") != NULL, "opened via prompt");
		free(resp);
	}

	/* cancel path */
	{
		char *resp = rpc_call(13, "command.run",
			"{\"name\":\"goto-line\",\"interactive\":true}");
		check(resp != NULL && strstr(resp, "prompt") != NULL, "goto interactive");
		prompt_id = 0;
		if (resp != NULL) {
			prompt_id = parse_json_id_after(strstr(resp, "\"prompt\""));
			free(resp);
		}
	}
	{
		char req[256] = {0};
		snprintf(req, sizeof(req),
			"{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"prompt.reply\","
			"\"params\":{\"id\":%lld,\"cancelled\":true}}",
			prompt_id);
		check(write_frame(req), "write cancel");
		runtime_rpc_pump();
		os_sleep_ms(10);
		runtime_rpc_pump();
		{
			char *resp = read_frame();
			check(resp != NULL && strstr(resp, "cancelled") != NULL, "cancelled error");
			free(resp);
		}
		check(g_app.listener_top == 0, "cancel cleared listener");
	}

	/* nested overwrite: interactive write-file → filename → yesno */
	{
		char overpath[512] = {0};
		snprintf(overpath, sizeof(overpath), "%s/nested.txt", dir);
		{
			auto (w, wok) = writer_open(ranged(overpath, strlen(overpath)),
				OpenWrite | OpenCreate | OpenTrunc, 0);
			check(wok, "write nested.txt");
			(void)w.write("v1\n");
			w.close();
		}
		{
			char pjson[640] = {0};
			snprintf(pjson, sizeof(pjson),
				"{\"name\":\"find-file\",\"args\":{\"path\":\"%s\"}}", overpath);
			char *resp = rpc_call(20, "command.run", pjson);
			check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "open nested");
			free(resp);
		}
		{
			Buffer *buf = buffer_current();
			check(buf != NULL, "nested buf");
			buf.file_mtime_ns = 1;
			auto (w, wok) = writer_open(ranged(overpath, strlen(overpath)),
				OpenWrite | OpenCreate | OpenTrunc, 0);
			check(wok, "change nested on disk");
			(void)w.write("v2\n");
			w.close();
		}
		{
			char *resp = rpc_call(21, "command.run",
				"{\"name\":\"write-file\",\"interactive\":true}");
			check(resp != NULL && strstr(resp, "prompt") != NULL, "write interactive prompt");
			prompt_id = 0;
			if (resp != NULL) {
				prompt_id = parse_json_id_after(strstr(resp, "\"prompt\""));
				free(resp);
			}
			check(prompt_id > 0, "write prompt id");
		}
		{
			char req[768] = {0};
			snprintf(req, sizeof(req),
				"{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"prompt.reply\","
				"\"params\":{\"id\":%lld,\"value\":\"%s\"}}",
				prompt_id, overpath);
			check(write_frame(req), "reply write path");
			runtime_rpc_pump();
			os_sleep_ms(10);
			runtime_rpc_pump();
			{
				char *resp = read_frame();
				check(resp != NULL, "nested prompt resp");
				if (resp != NULL) {
					fprintf(stderr, "nested write reply=%s\n", resp);
					check(strstr(resp, "\"status\":\"prompt\"") != NULL ||
						strstr(resp, "\"status\": \"prompt\"") != NULL,
						"nested status prompt");
					check(strstr(resp, "yesno") != NULL, "nested yesno");
					prompt_id = parse_json_id_after(strstr(resp, "\"prompt\""));
					free(resp);
				}
			}
		}
		{
			char req[256] = {0};
			snprintf(req, sizeof(req),
				"{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"prompt.reply\","
				"\"params\":{\"id\":%lld,\"yes\":true}}",
				prompt_id);
			check(write_frame(req), "reply overwrite yes");
			runtime_rpc_pump();
			os_sleep_ms(10);
			runtime_rpc_pump();
			{
				char *resp = read_frame();
				check(resp != NULL && strstr(resp, "\"ok\"") != NULL, "overwrite yes ok");
				free(resp);
			}
		}
		check(g_app.listener_top == 0, "no listeners after nested");
	}

	rpc_session_end();
}

int main() {
	g_fail = 0;
	test_args_direct();
	test_tcp_args_and_queries();
	test_tcp_interactive();
	rpc_session_end();
	fprintf(stderr, "runtime_rpc_test: done fail=%d\n", g_fail);
	if (g_fail != 0) {
		return 1;
	}
	return 0;
}
