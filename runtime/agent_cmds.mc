// runtime/agent_cmds.mc — M-x agent / set-agent (queue + background job → *agent*).
#include "json"
#include "buffer"
#include "window"
#include "display"
#include "minibuffer"
#include "str"
#include "path"
#include "os"
#include "job"
#include "term"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
	AgentQueueMax = 8,
	AgentTextMax = 1024,
	AgentPathMax = 4096,
	AgentNameMax = 32,
	AgentOptMax = 8,
	AgentCmdMax = 1024, /* must fit g_job_arg0 */
	AgentSessionMax = 80
};

struct AgentSuggestion {
	bool used;
	uint64_t id;
	char text[AgentTextMax];
	char path[AgentPathMax];
	int64_t line;
	int64_t offset;
};

/* Serialized CLI runs (FIFO). Separate from the RPC suggestion queue. */
struct AgentRun {
	bool used;
	char text[AgentTextMax];
	char path[AgentPathMax];
	char workdir[AgentPathMax];
	int64_t line;
};

static AgentSuggestion g_agent_q[AgentQueueMax];
static int g_agent_head;
static int g_agent_tail;
static int g_agent_count;
static uint64_t g_agent_next_id = 1;

static AgentRun g_agent_run_q[AgentQueueMax];
static int g_agent_run_head;
static int g_agent_run_tail;
static int g_agent_run_count;

static char g_agent_default[AgentNameMax];
static char g_agent_opts[AgentOptMax][AgentNameMax];
static int g_agent_opt_n;
static bool g_agent_choosing;
static char g_agent_running_path[AgentPathMax];
static char g_agent_session_path[AgentPathMax];
static char g_agent_session_id[AgentSessionMax];
static bool g_agent_hook_set;

/* Frozen when M-x agent opens; used at minibuffer confirm (not current buffer). */
static char g_agent_pending_path[AgentPathMax];
static char g_agent_pending_workdir[AgentPathMax];
static int64_t g_agent_pending_line;
static int64_t g_agent_pending_offset;
static bool g_agent_pending_set;

/* Candidates probed with os_look_path, in preference order. */
static const char* g_agent_candidates[] = {
	"grok",
	"claude",
	"codex",
	"agy",
	"opencode",
	NULL
};

static JsonValue* agent_json_i64(Pool* p, int64_t n) {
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

static int agent_detect() {
	int n = 0;
	pool p {
		for (int i = 0; g_agent_candidates[i] != NULL && n < AgentOptMax; i++) {
			const char* name = g_agent_candidates[i];
			auto (found, ok) = os_look_path(&p, ranged(name, strlen(name)));
			(void)found;
			if (ok) {
				snprintf(g_agent_opts[n], AgentNameMax, "%s", name);
				n++;
			}
		}
	}
	return n;
}

/* Prefer existing default; else first CLI on PATH. */
static bool agent_ensure_default() {
	if (g_agent_default[0] != 0) {
		return true;
	}
	int n = agent_detect();
	if (n <= 0) {
		return false;
	}
	snprintf(g_agent_default, sizeof(g_agent_default), "%s", g_agent_opts[0]);
	return true;
}

static void agent_choose_redraw(int sel) {
	char msg[256] = {
		0
	};
	int used = snprintf(msg, sizeof(msg), "agent: ");
	if (used < 0) {
		used = 0;
	}
	for (int i = 0; i < g_agent_opt_n && used + 1 < (int)sizeof(msg); i++) {
		const char* name = g_agent_opts[i];
		int piece = (i == sel)
			? snprintf(msg + used, sizeof(msg) - (size_t)used, "[%s]", name)
			: snprintf(msg + used, sizeof(msg) - (size_t)used, "%s", name);
		if (piece < 0) {
			break;
		}
		used += piece;
		if (i + 1 < g_agent_opt_n && used + 1 < (int)sizeof(msg)) {
			msg[used++] = ' ';
			msg[used] = 0;
		}
	}
	display_set_echo(ranged(msg, strlen(msg)));
}

bool agent_choose_active() {
	return g_agent_choosing;
}

const char* agent_default_name() {
	if (g_agent_default[0] == 0) {
		return NULL;
	}
	return g_agent_default;
}

bool agent_set_default(const char* name) {
	if (name == NULL || *name == 0) {
		g_agent_default[0] = 0;
		return false;
	}
	snprintf(g_agent_default, sizeof(g_agent_default), "%s", name);
	return true;
}

/* Wrap src in shell single quotes; ' → '\''. Returns false if dst too small. */
static bool agent_shell_quote(char* dst, size_t cap, const char* src) {
	size_t o = 0;
	if (dst == NULL || cap < 3 || src == NULL) {
		return false;
	}
	size_t nsrc = strlen(src);
	{
		char[..] d = ranged(dst, cap);
		const char[..] s = ranged(src, nsrc);
		d[o++] = '\'';
		for (size_t i = 0; i < nsrc; i++) {
			if (s[i] == '\'') {
				if (o + 4 >= cap) {
					return false;
				}
				d[o++] = '\'';
				d[o++] = '\\';
				d[o++] = '\'';
				d[o++] = '\'';
			} else {
				if (o + 1 >= cap) {
					return false;
				}
				d[o++] = s[i];
			}
		}
		if (o + 1 >= cap) {
			return false;
		}
		d[o++] = '\'';
		d[o] = 0;
	}
	return true;
}

/* session_id non-empty → resume that session for agents that support it. */
static bool agent_build_cmd(char* dst, size_t cap, const char* agent, const char* prompt,
	const char* session_id) {
	char q[AgentCmdMax] = {
		0
	};
	bool resume = session_id != NULL && *session_id != 0;
	if (dst == NULL || cap == 0 || agent == NULL || *agent == 0 || prompt == NULL) {
		return false;
	}
	if (!agent_shell_quote(q, sizeof(q), prompt)) {
		return false;
	}
	if (strcmp(agent, "grok") == 0) {
		int n = resume
			? snprintf(dst, cap, "grok -r %s -p --output-format json --always-approve -- %s",
				session_id, q)
			: snprintf(dst, cap, "grok -p --output-format json --always-approve -- %s", q);
		return n > 0 && (size_t)n < cap;
	}
	if (strcmp(agent, "claude") == 0) {
		int n = resume
			? snprintf(dst, cap,
				"claude -r %s -p --dangerously-skip-permissions -- %s", session_id, q)
			: snprintf(dst, cap, "claude -p --dangerously-skip-permissions -- %s", q);
		return n > 0 && (size_t)n < cap;
	}
	if (strcmp(agent, "agy") == 0) {
		/* agy wants -p='prompt'; JSON includes conversation_id. */
		int n = resume
			? snprintf(dst, cap,
				"agy --output-format json --dangerously-skip-permissions -r %s -p=%s",
				session_id, q)
			: snprintf(dst, cap,
				"agy --output-format json --dangerously-skip-permissions -p=%s", q);
		return n > 0 && (size_t)n < cap;
	}
	if (strcmp(agent, "opencode") == 0) {
		int n = resume
			? snprintf(dst, cap, "opencode run -s %s --auto -- %s", session_id, q)
			: snprintf(dst, cap, "opencode run --auto -- %s", q);
		return n > 0 && (size_t)n < cap;
	}
	if (strcmp(agent, "codex") == 0) {
		int n = snprintf(dst, cap, "codex exec -- %s", q);
		return n > 0 && (size_t)n < cap;
	}
	{
		int n = resume
			? snprintf(dst, cap, "%s -r %s -p -- %s", agent, session_id, q)
			: snprintf(dst, cap, "%s -p -- %s", agent, q);
		return n > 0 && (size_t)n < cap;
	}
}

/* Pull "sessionId" / "session_id" / "conversation_id" from JSON-ish stdout. */
static bool agent_scan_session_id(const char* raw, size_t n, char* dst, size_t cap) {
	static const char* keys[] = {
		"\"sessionId\"",
		"\"session_id\"",
		"\"conversation_id\"",
		NULL
	};
	if (raw == NULL || dst == NULL || cap < 2 || n == 0) {
		return false;
	}
	const char[..] rv = ranged(raw, n);
	char[..] out = ranged(dst, cap);
	for (int k = 0; keys[k] != NULL; k++) {
		const char* key = keys[k];
		size_t klen = strlen(key);
		const char[..] kv = ranged(key, klen);
		for (size_t i = 0; i + klen < n; i++) {
			bool match = true;
			for (size_t t = 0; t < klen; t++) {
				if (rv[i + t] != kv[t]) {
					match = false;
					break;
				}
			}
			if (!match) {
				continue;
			}
			size_t j = i + klen;
			while (j < n && (rv[j] == ' ' || rv[j] == '\t' || rv[j] == ':')) {
				j++;
			}
			if (j >= n || rv[j] != '"') {
				continue;
			}
			j++;
			size_t start = j;
			while (j < n && rv[j] != '"' && rv[j] != '\n' && rv[j] != '\r') {
				j++;
			}
			size_t len_id = j - start;
			if (len_id == 0 || len_id + 1 > cap) {
				continue;
			}
			for (size_t t = 0; t < len_id; t++) {
				out[t] = rv[start + t];
			}
			out[len_id] = 0;
			return true;
		}
	}
	return false;
}

/* Prefer human text fields from JSON; else leave body as raw. */
static bool agent_scan_result_text(const char* raw, size_t n, char* dst, size_t cap) {
	static const char* keys[] = {
		"\"text\"",
		"\"result\"",
		"\"response\"",
		NULL
	};
	if (raw == NULL || dst == NULL || cap < 2 || n == 0) {
		return false;
	}
	const char[..] rv = ranged(raw, n);
	char[..] out = ranged(dst, cap);
	for (int k = 0; keys[k] != NULL; k++) {
		const char* key = keys[k];
		size_t klen = strlen(key);
		const char[..] kv = ranged(key, klen);
		for (size_t i = 0; i + klen < n; i++) {
			bool match = true;
			for (size_t t = 0; t < klen; t++) {
				if (rv[i + t] != kv[t]) {
					match = false;
					break;
				}
			}
			if (!match) {
				continue;
			}
			size_t j = i + klen;
			while (j < n && (rv[j] == ' ' || rv[j] == '\t' || rv[j] == ':')) {
				j++;
			}
			if (j >= n || rv[j] != '"') {
				continue;
			}
			j++;
			size_t o = 0;
			while (j < n && rv[j] != '"' && o + 1 < cap) {
				if (rv[j] == '\\' && j + 1 < n) {
					j++;
					if (rv[j] == 'n') {
						out[o++] = '\n';
					} else if (rv[j] == 't') {
						out[o++] = '\t';
					} else {
						out[o++] = rv[j];
					}
					j++;
					continue;
				}
				out[o++] = rv[j++];
			}
			out[o] = 0;
			return o > 0;
		}
	}
	return false;
}

static Buffer* agent_ensure_buffer() {
	Buffer* buf = buffer_find_by_name("*agent*");
	if (buf != NULL) {
		return buf;
	}
	buf = buffer_new();
	if (buf == NULL) {
		return NULL;
	}
	buf.set_name("*agent*");
	if (!buffer_list_add(buf)) {
		return NULL;
	}
	return buffer_find_by_name("*agent*");
}

static void agent_append_lines(Buffer* buf, const char* text) {
	if (buf == NULL || text == NULL) {
		return;
	}
	const char* p = text;
	while (*p != 0) {
		const char* nl = strchr(p, '\n');
		size_t n = nl != NULL ? (size_t)(nl - p) : strlen(p);
		(void)buf.append_line(ranged(p, n));
		if (nl == NULL) {
			break;
		}
		p = nl + 1;
	}
}

static void agent_present(Buffer* buf) {
	if (buf == NULL) {
		return;
	}
	buffer_set_current(buf);
	window_switch_buffer(buf);
	Window* w = window_current();
	if (w != NULL) {
		w.should_redraw = true;
		w.should_update_mode_line = true;
	}
}

static void agent_on_job_done(int exit_code, char* raw, size_t n, bool truncated, char* cmd) {
	char session[AgentSessionMax] = {
		0
	};
	char body[65536] = {
		0
	};
	char echo[96] = {
		0
	};
	Buffer* buf = agent_ensure_buffer();
	bool have_text = agent_scan_result_text(raw, n, body, sizeof(body));
	bool have_session = agent_scan_session_id(raw, n, session, sizeof(session));

	if (have_session && g_agent_running_path[0] != 0) {
		snprintf(g_agent_session_id, sizeof(g_agent_session_id), "%s", session);
		snprintf(g_agent_session_path, sizeof(g_agent_session_path), "%s",
			g_agent_running_path);
	}

	if (buf == NULL) {
		snprintf(echo, sizeof(echo), "[agent exit %d]", exit_code);
		display_set_echo(ranged(echo, strlen(echo)));
		return;
	}
	{
		bool was_ro = buf.is_readonly;
		buf.is_readonly = false;
		buf.lang_mode = LModeMarkdown;
		buf.soft_wrap = true;
		if (buf.line_count_i() > 1 ||
			(buf.line(1) != NULL && buf.line(1).byte_len() > 0)) {
			(void)buf.append_line("");
			(void)buf.append_line("---");
		}
		{
			char head[700] = {
				0
			};
			if (have_session) {
				snprintf(head, sizeof(head), "# exit=%d session=%s", exit_code, session);
			} else {
				snprintf(head, sizeof(head), "# exit=%d", exit_code);
			}
			(void)buf.append_line(ranged(head, strlen(head)));
		}
		if (cmd != NULL && *cmd != 0) {
			char cl[600] = {
				0
			};
			snprintf(cl, sizeof(cl), "$ %s", cmd);
			(void)buf.append_line(ranged(cl, strlen(cl)));
		}
		(void)buf.append_line("");
		if (have_text) {
			agent_append_lines(buf, body);
		} else if (raw != NULL && n > 0) {
			size_t off = 0;
			char linebuf[1024] = {
				0
			};
			const char[..] rv = ranged(raw, n);
			while (off < n) {
				size_t start = off;
				while (off < n && rv[off] != '\n') {
					off++;
				}
				size_t len_line = off - start;
				if (off < n && rv[off] == '\n') {
					off++;
				}
				if (len_line >= sizeof(linebuf)) {
					len_line = sizeof(linebuf) - 1;
				}
				memcpy(linebuf, raw + start, len_line);
				linebuf[len_line] = 0;
				(void)buf.append_line(ranged(linebuf, strlen(linebuf)));
			}
		}
		if (truncated) {
			(void)buf.append_line("[output truncated]");
		}
		buf.is_changed = false;
		buf.is_readonly = true;
		(void)was_ro;
		if (exit_code != 0) {
			agent_present(buf);
		}
	}
	snprintf(echo, sizeof(echo), "[agent exit %d]", exit_code);
	display_set_echo(ranged(echo, strlen(echo)));
}

static void agent_ensure_hook() {
	if (g_agent_hook_set) {
		return;
	}
	job_set_agent_done(agent_on_job_done);
	g_agent_hook_set = true;
}

/* Capture path/line/workdir at M-x agent open — not later at kick/confirm. */
static void agent_snapshot_point() {
	g_agent_pending_path[0] = 0;
	g_agent_pending_workdir[0] = 0;
	g_agent_pending_line = 0;
	g_agent_pending_offset = 0;
	g_agent_pending_set = true;
	Buffer* buf = buffer_current();
	Window* w = window_current();
	if (buf != NULL && len(buf.file_name) > 0) {
		snprintf(g_agent_pending_path, sizeof(g_agent_pending_path), "%.*s",
			(int)len(buf.file_name), ptr(buf.file_name));
	} else if (buf != NULL && len(buf.name) > 0) {
		snprintf(g_agent_pending_path, sizeof(g_agent_pending_path), "%.*s",
			(int)len(buf.name), ptr(buf.name));
	}
	Location cur = {
		0
	};
	if (w != NULL) {
		cur = w.cursor;
	} else if (buf != NULL) {
		cur = buf.cursor;
	}
	g_agent_pending_line = cur.line;
	g_agent_pending_offset = (int64_t)cur.offset;
	if (g_agent_pending_path[0] != 0) {
		char[..] p = ranged(g_agent_pending_path, strlen(g_agent_pending_path));
		char[..] d = p.dir();
		if (len(d) > 0 && ptr(d) != NULL) {
			snprintf(g_agent_pending_workdir, sizeof(g_agent_pending_workdir),
				"%.*s", (int)len(d), ptr(d));
		}
	}
}

/* Start the next queued run if the job slot is free. */
void agent_kick() {
	char prompt[AgentTextMax + 128] = {
		0
	};
	char cmd[AgentCmdMax] = {
		0
	};

	agent_ensure_hook();
	while (!job_running() && g_agent_run_count > 0) {
		if (!agent_ensure_default()) {
			return;
		}
		AgentRun* r = &g_agent_run_q[g_agent_run_head];
		if (!r.used) {
			return;
		}
		if (r.path[0] != 0) {
			snprintf(prompt, sizeof(prompt), "%s\n\n(at %s:%d)", r.text, r.path,
				(int)r.line);
		} else {
			snprintf(prompt, sizeof(prompt), "%s", r.text);
		}
		const char* sid = NULL;
		if (r.path[0] != 0 && g_agent_session_id[0] != 0 &&
			strcmp(r.path, g_agent_session_path) == 0) {
			sid = g_agent_session_id;
		}
		if (!agent_build_cmd(cmd, sizeof(cmd), g_agent_default, prompt, sid)) {
			display_set_echo("[agent prompt too long]");
			r.used = false;
			g_agent_run_head = (g_agent_run_head + 1) % AgentQueueMax;
			g_agent_run_count--;
			continue;
		}
		if (!job_start_agent(cmd, r.workdir[0] != 0 ? r.workdir : NULL)) {
			if (job_running()) {
				return; /* slot busy; keep head and retry after job_poll */
			}
			/* Hard start failure — drop this run (echo already set). */
			r.used = false;
			g_agent_run_head = (g_agent_run_head + 1) % AgentQueueMax;
			g_agent_run_count--;
			continue;
		}
		snprintf(g_agent_running_path, sizeof(g_agent_running_path), "%s", r.path);
		r.used = false;
		g_agent_run_head = (g_agent_run_head + 1) % AgentQueueMax;
		g_agent_run_count--;
		return;
	}
}

bool cmd_agent_enqueue(const char* text) {
	char path[AgentPathMax] = {
		0
	};
	char workdir[AgentPathMax] = {
		0
	};

	if (text == NULL || *text == 0) {
		display_set_echo("[empty suggestion]");
		return false;
	}
	if (!agent_ensure_default()) {
		display_set_echo("[no agent CLIs on PATH (grok/claude/codex/agy/opencode)]");
		return false;
	}
	if (g_agent_run_count >= AgentQueueMax) {
		display_set_echo("[agent queue full]");
		return false;
	}
	/* Prefer snapshot from M-x agent open; fall back only if somehow unset. */
	if (g_agent_pending_set) {
		snprintf(path, sizeof(path), "%s", g_agent_pending_path);
		snprintf(workdir, sizeof(workdir), "%s", g_agent_pending_workdir);
	} else {
		agent_snapshot_point();
		snprintf(path, sizeof(path), "%s", g_agent_pending_path);
		snprintf(workdir, sizeof(workdir), "%s", g_agent_pending_workdir);
	}
	int64_t line = g_agent_pending_line;
	int64_t offset = g_agent_pending_offset;
	g_agent_pending_set = false;

	if (g_agent_count < AgentQueueMax) {
		AgentSuggestion* s = &g_agent_q[g_agent_tail];
		memset(s, 0, sizeof(*s));
		s.used = true;
		s.id = g_agent_next_id++;
		if (s.id == 0) {
			s.id = g_agent_next_id++;
		}
		snprintf(s.text, sizeof(s.text), "%s", text);
		snprintf(s.path, sizeof(s.path), "%s", path);
		s.line = line;
		s.offset = offset;
		g_agent_tail = (g_agent_tail + 1) % AgentQueueMax;
		g_agent_count++;
	}

	{
		AgentRun* r = &g_agent_run_q[g_agent_run_tail];
		memset(r, 0, sizeof(*r));
		r.used = true;
		snprintf(r.text, sizeof(r.text), "%s", text);
		snprintf(r.path, sizeof(r.path), "%s", path);
		snprintf(r.workdir, sizeof(r.workdir), "%s", workdir);
		r.line = line;
		g_agent_run_tail = (g_agent_run_tail + 1) % AgentQueueMax;
		g_agent_run_count++;
	}

	agent_kick();
	if (g_agent_run_count > 0) {
		char msg[80] = {
			0
		};
		snprintf(msg, sizeof(msg), "[agent queued (%d)]", g_agent_run_count);
		display_set_echo(ranged(msg, strlen(msg)));
	}
	return true;
}

JsonValue* agent_suggestion_take(Pool* p) {
	if (p == NULL) {
		return NULL;
	}
	if (g_agent_count == 0) {
		return json_null(p);
	}
	AgentSuggestion* s = &g_agent_q[g_agent_head];
	JsonValue* obj = json_object(p);
	if (obj == NULL) {
		return NULL;
	}
	if (!obj.set(p, "id", agent_json_i64(p, (int64_t)s.id)) ||
		!obj.set(p, "text", json_string(p, str_from_cstr(s.text))) ||
		!obj.set(p, "path", json_string(p, str_from_cstr(s.path))) ||
		!obj.set(p, "line", agent_json_i64(p, s.line)) ||
		!obj.set(p, "offset", agent_json_i64(p, s.offset))) {
		return NULL;
	}
	if (g_agent_default[0] != 0) {
		(void)obj.set(p, "agent", json_string(p, str_from_cstr(g_agent_default)));
	}
	s.used = false;
	g_agent_head = (g_agent_head + 1) % AgentQueueMax;
	g_agent_count--;
	return obj;
}

bool agent_choose_handle_key(uint32_t key) {
	PromptListener* L = top_listener();
	if (!g_agent_choosing || L == NULL || L.kind != ListenerAskChoose) {
		return false;
	}
	int sel = L.ask_phase;
	if (sel < 0) {
		sel = 0;
	}
	if (sel >= g_agent_opt_n) {
		sel = g_agent_opt_n > 0 ? g_agent_opt_n - 1 : 0;
	}
	if (key == 27 || key == (TermCTL | (uint32_t)'G') || key == 0x07) {
		g_agent_choosing = false;
		pop_listener();
		display_set_echo("Quit");
		return true;
	}
	if (key == TermKeyEnter || key == (uint32_t)'\r' || key == (uint32_t)'\n' ||
		key == (TermCTL | (uint32_t)'M') || key == (TermCTL | (uint32_t)'J')) {
		if (g_agent_opt_n > 0) {
			snprintf(g_agent_default, sizeof(g_agent_default), "%s", g_agent_opts[sel]);
		}
		g_agent_choosing = false;
		pop_listener();
		{
			char msg[80] = {
				0
			};
			snprintf(msg, sizeof(msg), "[agent %s]", g_agent_default);
			display_set_echo(ranged(msg, strlen(msg)));
		}
		return true;
	}
	if (key == TermKeyLeft || key == (TermCTL | (uint32_t)'B') || key == TermKeyUp) {
		if (sel > 0) {
			sel--;
		}
		L.ask_phase = sel;
		agent_choose_redraw(sel);
		return true;
	}
	if (key == TermKeyRight || key == (TermCTL | (uint32_t)'F') || key == TermKeyDown) {
		if (sel + 1 < g_agent_opt_n) {
			sel++;
		}
		L.ask_phase = sel;
		agent_choose_redraw(sel);
		return true;
	}
	return true;
}

bool cmd_set_agent(bool f, int n) {
	(void)f;
	(void)n;
	g_agent_opt_n = agent_detect();
	if (g_agent_opt_n <= 0) {
		display_set_echo("[no agent CLIs on PATH (grok/claude/codex/agy/opencode)]");
		return false;
	}
	int sel = 0;
	if (g_agent_default[0] != 0) {
		for (int i = 0; i < g_agent_opt_n; i++) {
			if (strcmp(g_agent_opts[i], g_agent_default) == 0) {
				sel = i;
				break;
			}
		}
	}
	g_agent_choosing = true;
	push_listener(ListenerAskChoose);
	{
		PromptListener* L = top_listener();
		if (L != NULL) {
			L.ask_phase = sel;
		}
	}
	agent_choose_redraw(sel);
	return true;
}

bool cmd_agent(bool f, int n) {
	(void)f;
	(void)n;
	(void)agent_ensure_default();
	agent_snapshot_point();
	push_listener(ListenerAskString);
	{
		PromptListener* L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskAgent;
		}
	}
	if (g_agent_default[0] != 0) {
		char prompt[64] = {
			0
		};
		snprintf(prompt, sizeof(prompt), "Agent prompt (%s): ", g_agent_default);
		minibuffer_begin(ranged(prompt, strlen(prompt)), 0);
	} else {
		minibuffer_begin("Agent prompt: ", 0);
	}
	return true;
}
