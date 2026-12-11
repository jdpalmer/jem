#include "runtime"
#include "buffer"
#include "window"
#include "display"
#include "minibuffer"
#include "json"
#include "job"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

static void check(bool value) {
	if (!value) {
		abort();
	}
}

static Window* g_win;

static void setup() {
	buffer_list_init();
	Buffer* buf = buffer_current();
	check(buf != NULL);
	check(buf.load_bytes("hello\n", 6, EModeLF));
	buf.set_file_name(ranged("/tmp/agent-test.mc", 19));
	if (g_win == NULL) {
		g_win = window_create();
		check(g_win != NULL);
		window_select(g_win);
	} else {
		memset(&window_active, 0, sizeof(window_active));
		window_active.windows[0] = g_win;
		window_active.count = 1;
		g_win.buffer = buf;
		window_select(g_win);
	}
	g_win.cursor.line = 1;
	g_win.cursor.offset = 0;
}

static void test_enqueue_take() {
	setup();
	check(agent_set_default("grok"));
	check(cmd_agent_enqueue("fix the thing"));
	check(job_running() ||
		strstr(display_echo_text(), "running") != NULL ||
		strstr(display_echo_text(), "busy") != NULL ||
		strstr(display_echo_text(), "agent") != NULL);
	if (job_running()) {
		check(job_cancel());
	}
	pool p {
		JsonValue* v = agent_suggestion_take(&p);
		check(v != NULL);
		check(v.kind() == JsonObject);
		auto (text_v, tf) = v.get("text");
		check(tf);
		auto (ts, tok) = text_v.as_string();
		check(tok);
		check(ts.eq("fix the thing"));
		auto (path_v, pf) = v.get("path");
		check(pf);
		auto (ps, pok) = path_v.as_string();
		check(pok);
		check(ps.eq("/tmp/agent-test.mc"));
		JsonValue* empty = agent_suggestion_take(&p);
		check(empty != NULL);
		check(empty.kind() == JsonNull);
	}
}

static void test_empty_rejected() {
	setup();
	check(agent_set_default("grok"));
	check(!cmd_agent_enqueue(""));
	check(!cmd_agent_enqueue(NULL));
}

static void test_auto_default_or_none() {
	setup();
	(void)agent_set_default("");
	if (cmd_agent_enqueue("hi")) {
		check(agent_default_name() != NULL);
		if (job_running()) {
			check(job_cancel());
		}
	} else {
		check(strstr(display_echo_text(), "no agent") != NULL);
	}
}

static void test_prompt() {
	char shown[128] = {
		0
	};
	setup();
	(void)agent_set_default("");
	check(cmd_agent(false, 1));
	check(minibuffer_active());
	minibuffer_format(shown, sizeof(shown));
	if (agent_default_name() != NULL) {
		check(strstr(shown, agent_default_name()) != NULL);
	}
	minibuffer_cancel();
	pop_listener();
}

static void test_set_agent_detects_or_explains() {
	setup();
	/* Either opens a choose menu (CLIs present) or echoes none found. */
	(void)cmd_set_agent(false, 1);
	if (agent_choose_active()) {
		check(top_listener() != NULL);
		check(agent_choose_handle_key(27)); /* cancel */
		check(!agent_choose_active());
	} else {
		check(strstr(display_echo_text(), "no agent") != NULL);
	}
}

static void test_serial_queue() {
	setup();
	check(agent_set_default("grok"));
	check(cmd_agent_enqueue("first"));
	if (!job_running()) {
		return; /* no shell/job in this env */
	}
	check(cmd_agent_enqueue("second"));
	check(strstr(display_echo_text(), "queued") != NULL);
	check(job_cancel());
	agent_kick();
	check(job_running());
	check(job_cancel());
	/* Drain RPC suggestions from both enqueues. */
	pool p {
		(void)agent_suggestion_take(&p);
		(void)agent_suggestion_take(&p);
	}
}

static void test_snapshot_not_current_buffer() {
	setup();
	check(agent_set_default("grok"));
	Buffer* buf = buffer_current();
	check(buf != NULL);
	buf.set_file_name(ranged("/tmp/agent-test.mc", 19));
	check(cmd_agent(false, 1)); /* snapshots agent-test */
	buf.set_file_name(ranged("/tmp/moved-away.mc", 20));
	check(cmd_agent_enqueue("use snapshot"));
	if (job_running()) {
		check(job_cancel());
	}
	pool p {
		JsonValue* v = agent_suggestion_take(&p);
		check(v != NULL);
		auto (path_v, pf) = v.get("path");
		check(pf);
		auto (ps, pok) = path_v.as_string();
		check(pok);
		check(ps.eq("/tmp/agent-test.mc"));
	}
	minibuffer_cancel();
	pop_listener();
}

int main() {
	test_enqueue_take();
	test_empty_rejected();
	test_auto_default_or_none();
	test_prompt();
	test_set_agent_detects_or_explains();
	test_serial_queue();
	test_snapshot_not_current_buffer();
	return 0;
}
