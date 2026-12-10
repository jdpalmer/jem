#include "runtime"
#include "buffer"
#include "window"
#include "display"

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void check(bool value) {
	if (!value) {
		abort();
	}
}

static Window *g_win;

static Window *setup(const char *text) {
	buffer_list_init();
	Buffer *buf = buffer_current();
	check(buf != NULL);
	check(buf.load_bytes(text, strlen(text), EModeLF));
	if (g_win == NULL) {
		g_win = window_create();
		check(g_win != NULL);
		window_select(g_win);
	} else {
		memset(&window_active, 0, sizeof(window_active));
		window_active.windows[0] = g_win;
		window_active.count = 1;
		g_win.buffer = buf;
		g_win.cursor.line = 1;
		g_win.cursor.offset = 0;
		window_select(g_win);
	}
	return g_win;
}

static void test_kill_buffer_confirm() {
	(void)setup("x");
	Buffer *other = buffer_new();
	check(other != NULL);
	other.set_name("victim");
	check(buffer_list_add(other));
	buffer_set_current(other);
	g_win.buffer = other;
	size_t before = len(buffer_all);
	check(cmd_kill_buffer(false, 0));
	misc_kill_pending_yes();
	check(len(buffer_all) == before - 1);
	check(buffer_find_by_name("victim") == NULL);
}

/* Plain C-x k passes (false, 1); must kill current file, not buffer_all[0] (*scratch*). */
static void test_kill_buffer_default_n_is_current() {
	(void)setup("x");
	Buffer *scratch = buffer_current();
	check(scratch != NULL);
	check(scratch.is_scratch());
	Buffer *file = buffer_new();
	check(file != NULL);
	file.set_name("LICENSE.md");
	check(buffer_list_add(file));
	buffer_set_current(file);
	g_win.buffer = file;
	size_t before = len(buffer_all);
	check(cmd_kill_buffer(false, 1));
	misc_kill_pending_yes();
	check(len(buffer_all) == before - 1);
	check(buffer_find_by_name("LICENSE.md") == NULL);
	check(buffer_current() == scratch);
}

int main() {
	/* scratch reject + delete-this-file args covered by runtime/runtime_rpc_test.mc */
	test_kill_buffer_confirm(); /* keeps TUI yes-confirm listener path */
	test_kill_buffer_default_n_is_current();
	return 0;
}
