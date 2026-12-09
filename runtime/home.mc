// runtime/home.mc — *home* bookmarks/recents buffer.
#include "buffer"
#include "window"
#include "display"
#include "markring"
#include "job"
#include "mode"
#include "str"

#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char[..] HomeName = "*home*";

static Buffer *home_ensure_buf() {
	Buffer *buf = buffer_find_by_name(HomeName);
	if (buf != NULL) {
		return buf;
	}
	buf = buffer_new();
	if (buf == NULL) {
		return NULL;
	}
	buf.set_name(HomeName);
	if (!buffer_list_add(buf)) {
		return NULL;
	}
	return buffer_find_by_name(HomeName);
}

static void home_present(Buffer *buf) {
	if (buf == NULL) {
		return;
	}
	{
		Window *cur = window_current();
		if (cur != NULL) {
			markring_push(cur.cursor);
		}
	}
	buffer_set_current(buf);
	window_switch_buffer(buf);
	Window *w = window_current();
	if (w == NULL) {
		return;
	}
	Location loc = { .line = 1, .offset = 0 };
	w.top_line = 1;
	w.set_cursor(loc);
	w.mark.line = 0;
	w.mark.offset = 0;
	w.h_scroll = 0;
	w.should_redraw = true;
	w.should_update_mode_line = true;
}

static bool home_append_path(Buffer *buf, const char *path) {
	char line[JobPathMax + 8] = {0};
	if (buf == NULL || path == NULL || *path == 0) {
		return false;
	}
	snprintf(line, sizeof(line), "`%s`", path);
	Line *ln = buf.append_line(ranged(line, strlen(line)));
	if (ln == NULL) {
		return false;
	}
	ln.metadata = job_loc_alloc((char *)path, 1, 0);
	return true;
}

static bool home_fill(Buffer *buf) {
	if (buf == NULL) {
		return false;
	}
	(void)state_prune();
	buf.clear();
	buf.set_file_name(str_empty());
	buf.lang_mode = LModeMarkdown;
	buf.is_changed = false;

	if (buf.append_line("# Home") == NULL) {
		return false;
	}
	if (buf.append_line("") == NULL) {
		return false;
	}
	if (buf.append_line("## Bookmarks") == NULL) {
		return false;
	}
	int nb = state_bookmark_count();
	if (nb == 0) {
		if (buf.append_line("(none)") == NULL) {
			return false;
		}
	} else {
		int i = 0;
		for (; i < nb; i++) {
			const char *p = state_bookmark_at(i);
			if (p == NULL) {
				continue;
			}
			if (!home_append_path(buf, p)) {
				return false;
			}
		}
	}
	if (buf.append_line("") == NULL) {
		return false;
	}
	if (buf.append_line("## Recent") == NULL) {
		return false;
	}
	int nr = state_recent_count();
	if (nr == 0) {
		if (buf.append_line("(none)") == NULL) {
			return false;
		}
	} else {
		int i = 0;
		for (; i < nr; i++) {
			const char *p = state_recent_at(i);
			if (p == NULL) {
				continue;
			}
			if (!home_append_path(buf, p)) {
				return false;
			}
		}
	}
	buf.is_changed = false;
	buf.cursor.line = 1;
	buf.cursor.offset = 0;
	return true;
}

bool cmd_home(bool f, int n) {
	(void)f;
	(void)n;
	Buffer *buf = home_ensure_buf();
	if (buf == NULL) {
		display_set_echo("[home failed]");
		return false;
	}
	bool was_ro = buf.is_readonly;
	buf.is_readonly = false;
	if (!home_fill(buf)) {
		buf.is_readonly = was_ro;
		display_set_echo("[home failed]");
		return false;
	}
	buf.is_readonly = true;
	home_present(buf);
	return true;
}

bool cmd_bookmark_toggle(bool f, int n) {
	(void)f;
	(void)n;
	Buffer *buf = buffer_current();
	if (buf == NULL || len(buf.file_name) == 0) {
		display_set_echo("[no file to bookmark]");
		return false;
	}
	{
		auto (added, ok) = state_bookmark_toggle(buf.file_name);
		if (!ok) {
			display_set_echo("[bookmark failed]");
			return false;
		}
		if (added) {
			display_set_echo("[bookmarked]");
		} else {
			display_set_echo("[bookmark removed]");
		}
	}
	{
		Window *w = window_current();
		if (w != NULL) {
			w.should_update_mode_line = true;
		}
	}
	return true;
}
