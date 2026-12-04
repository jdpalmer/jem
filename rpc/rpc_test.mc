// rpc — listen/discovery/JSON-RPC framing smoke (loopback TCP).
import "rpc";
import "event";
import "net";
import "fs";
import "json";
import "os";
import "str";
/* JsonValue used via rpc_pending_args */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

static int g_fail;
/* Poll.add_file retains File*; keep clients in static storage. */
static File g_cli;
static bool g_cli_open;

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

[[provides]] static JsonValue* test_hook([[region]] Pool* p, const char* method, const JsonValue* params, const char** err) {
	(void)params;
	if (err != NULL) {
		*err = NULL;
	}
	if (method != NULL && strcmp(method, "command.list") == 0) {
		JsonValue* arr = json_array(p);
		JsonValue* obj = json_object(p);
		if (arr == NULL || obj == NULL) {
			if (err != NULL) {
				*err = "oom";
			}
			return NULL;
		}
		if (!obj.set(p, "name", json_string(p, "forward-char")) ||
			!obj.set(p, "doc", json_string(p, "move forward")) ||
			!arr.push(p, obj)) {
			if (err != NULL) {
				*err = "oom";
			}
			return NULL;
		}
		return arr;
	}
	if (err != NULL) {
		*err = "Method not found";
	}
	return NULL;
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
	for (; spins < 50; spins++) {
		Poll pol = {0};
		pol.init();
		(void)pol.add_file(&g_cli, PollIn);
		{
			auto (ready, ok) = pol.wait(50);
			pol.close();
			if (!ok || ready <= 0) {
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

static void test_rpc_session() {
	fprintf(stderr, "rpc_test: start\n");
	check(rpc_init("127.0.0.1:0", "rpc-test", "tok-test-1"), "rpc_init");
	rpc_set_hook(test_hook); /* after init: rpc_init clears hooks */
	check(rpc_is_enabled(), "enabled");
	{
		const char *addr = rpc_bound_address();
		const char *disc = rpc_get_discovery_path();
		const char *tok = rpc_get_token();
		check(addr != NULL && strlen(addr) > 0, "bound address");
		check(disc != NULL && strlen(disc) > 0, "discovery path");
		check(tok != NULL && strcmp(tok, "tok-test-1") == 0, "token override");
		fprintf(stderr, "rpc_test: addr=%s disc=%s\n",
			addr != NULL ? addr : "?", disc != NULL ? disc : "?");
		{
			auto (info, ok) = fs_stat(ranged(disc, strlen(disc)));
			(void)info;
			check(ok, "discovery file exists");
		}

		{
			auto (c, cok) = net_dial("tcp", ranged(addr, strlen(addr)));
			check(cok, "dial");
			if (!cok) {
				rpc_shutdown();
				return;
			}
			g_cli = c;
			g_cli_open = true;
		}
		rpc_poll();
		os_sleep_ms(10);
		rpc_poll();

		{
			char req[256] = {0};
			snprintf(req, sizeof(req),
				"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"token\":\"%s\"}}",
				tok);
			check(write_frame(req), "write init");
			os_sleep_ms(10);
			rpc_poll();
			rpc_poll();
			char *resp = read_frame();
			check(resp != NULL, "init response");
			if (resp != NULL) {
				fprintf(stderr, "rpc_test: init=%s\n", resp);
				check(strstr(resp, "\"result\"") != NULL, "init has result");
				check(strstr(resp, "command.list") != NULL, "init lists methods");
				free(resp);
			}
		}
		{
			const char *list =
				"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"command.list\",\"params\":{}}";
			check(write_frame(list), "write list");
			os_sleep_ms(10);
			rpc_poll();
			rpc_poll();
			char *resp = read_frame();
			check(resp != NULL, "list response");
			if (resp != NULL) {
				fprintf(stderr, "rpc_test: list=%s\n", resp);
				check(strstr(resp, "forward-char") != NULL, "list has command");
				free(resp);
			}
		}
		/* command.run enqueues EventCommand; simulate main-loop complete. */
		{
			const char *run =
				"{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"command.run\","
				"\"params\":{\"name\":\"forward-char\"}}";
			check(write_frame(run), "write run");
			os_sleep_ms(10);
			rpc_poll();
			rpc_poll();
			{
				Event e = {EventNone};
				bool got = event_try_dequeue(&e);
				check(got && e.kind == EventCommand, "run enqueued EventCommand");
				check(strcmp(e.command_name, "forward-char") == 0, "run name");
				check(e.rpc_id != 0, "run rpc_id");
				if (got && e.rpc_id != 0) {
					rpc_complete(e.rpc_id, true, NULL);
				}
				event_free(&e);
			}
			{
				char *resp = read_frame();
				check(resp != NULL, "run response");
				if (resp != NULL) {
					fprintf(stderr, "rpc_test: run=%s\n", resp);
					check(strstr(resp, "\"ok\"") != NULL, "run ok result");
					check(strstr(resp, "\"error\"") == NULL, "run not error");
					free(resp);
				}
			}
		}
		{
			const char *run =
				"{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"command.run\","
				"\"params\":{\"name\":\"find-file\"}}";
			check(write_frame(run), "write run prompt");
			os_sleep_ms(10);
			rpc_poll();
			rpc_poll();
			{
				Event e = {EventNone};
				bool got = event_try_dequeue(&e);
				check(got && e.kind == EventCommand, "prompt run enqueued");
				if (got && e.rpc_id != 0) {
					rpc_complete(e.rpc_id, false, "needs_prompt");
				}
				event_free(&e);
			}
			{
				char *resp = read_frame();
				check(resp != NULL, "prompt run response");
				if (resp != NULL) {
					fprintf(stderr, "rpc_test: needs_prompt=%s\n", resp);
					check(strstr(resp, "needs_prompt") != NULL, "needs_prompt message");
					check(strstr(resp, "\"error\"") != NULL, "needs_prompt is error");
					free(resp);
				}
			}
		}
		/* args-first: params retained on pending until complete. */
		{
			const char *run =
				"{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"command.run\","
				"\"params\":{\"name\":\"find-file\",\"args\":{\"path\":\"/tmp/x\"}}}";
			check(write_frame(run), "write run args");
			os_sleep_ms(10);
			rpc_poll();
			rpc_poll();
			{
				Event e = {EventNone};
				bool got = event_try_dequeue(&e);
				check(got && e.kind == EventCommand, "args run enqueued");
				if (got && e.rpc_id != 0) {
					pool evp {
						auto (args, args_ok) = rpc_pending_args(&evp, e.rpc_id);
						check(args_ok && args != NULL, "args present on pending");
						check(!rpc_pending_interactive(e.rpc_id), "args run not interactive");
						rpc_complete(e.rpc_id, true, NULL);
					}
				}
				event_free(&e);
			}
			{
				char *resp = read_frame();
				check(resp != NULL, "args run response");
				if (resp != NULL) {
					fprintf(stderr, "rpc_test: args_run=%s\n", resp);
					check(strstr(resp, "\"ok\"") != NULL, "args run ok");
					free(resp);
				}
			}
		}
		/* interactive: offer prompt, then prompt.reply event. */
		{
			const char *run =
				"{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"command.run\","
				"\"params\":{\"name\":\"find-file\",\"interactive\":true}}";
			uint64_t prompt_id = 0;
			check(write_frame(run), "write interactive run");
			os_sleep_ms(10);
			rpc_poll();
			rpc_poll();
			{
				Event e = {EventNone};
				bool got = event_try_dequeue(&e);
				check(got && e.kind == EventCommand, "interactive run enqueued");
				check(got && rpc_pending_interactive(e.rpc_id), "interactive flag");
				if (got && e.rpc_id != 0) {
					prompt_id = rpc_offer_prompt(e.rpc_id, "filename", "Find file: ");
					check(prompt_id != 0, "offer prompt id");
				}
				event_free(&e);
			}
			{
				char *resp = read_frame();
				check(resp != NULL, "interactive run response");
				if (resp != NULL) {
					fprintf(stderr, "rpc_test: interactive=%s\n", resp);
					check(strstr(resp, "\"status\":\"prompt\"") != NULL ||
						strstr(resp, "\"status\": \"prompt\"") != NULL,
						"interactive status prompt");
					check(strstr(resp, "filename") != NULL, "interactive kind");
					free(resp);
				}
			}
			{
				char req[256] = {0};
				snprintf(req, sizeof(req),
					"{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"prompt.reply\","
					"\"params\":{\"id\":%lld,\"value\":\"/tmp/y\"}}",
					(int64_t)prompt_id);
				check(write_frame(req), "write prompt.reply");
				os_sleep_ms(10);
				rpc_poll();
				rpc_poll();
			}
			{
				Event e = {EventNone};
				bool got = event_try_dequeue(&e);
				check(got && e.kind == EventPromptReply, "prompt.reply enqueued");
				check(got && e.prompt_id == prompt_id, "prompt.reply id");
				check(got && strcmp(e.prompt_value, "/tmp/y") == 0, "prompt.reply value");
				if (got && e.reply_rpc_id != 0) {
					rpc_prompt_close(prompt_id);
					rpc_complete(e.reply_rpc_id, true, NULL);
				}
				event_free(&e);
			}
			{
				char *resp = read_frame();
				check(resp != NULL, "prompt.reply response");
				if (resp != NULL) {
					fprintf(stderr, "rpc_test: prompt.reply=%s\n", resp);
					check(strstr(resp, "\"ok\"") != NULL, "prompt.reply ok");
					free(resp);
				}
			}
		}

		cli_close();
		{
			auto (c2, cok2) = net_dial("tcp", ranged(addr, strlen(addr)));
			if (cok2) {
				g_cli = c2;
				g_cli_open = true;
				rpc_poll();
				{
					const char *bad =
						"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"token\":\"nope\"}}";
					check(write_frame(bad), "write bad init");
					rpc_poll();
					char *resp = read_frame();
					if (resp != NULL) {
						check(strstr(resp, "unauthorized") != NULL ||
							strstr(resp, "\"error\"") != NULL,
							"unauthorized body");
						free(resp);
					}
				}
				cli_close();
			} else {
				c2.close();
				check(false, "dial2");
			}
		}
	}
	rpc_shutdown();
	check(!rpc_is_enabled(), "shutdown clears enabled");
	fprintf(stderr, "rpc_test: done fail=%d\n", g_fail);
}

int main() {
	g_fail = 0;
	test_rpc_session();
	if (g_fail != 0) {
		fprintf(stderr, "%d checks failed\n", g_fail);
		return 1;
	}
	return 0;
}
