// runtime/home.mc — *home* bookmarks/recents buffer.
#include "buffer"
#include "window"
#include "display"
#include "markring"
#include "job"
#include "mode"
#include "os"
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

/* Strip trailing newline from #embed VERSION. */
static void home_version_into(char *out, size_t cap) {
	const char[..] ver = app_version;
	size_t vlen = len(ver);
	if (out == NULL || cap == 0) {
		return;
	}
	*out = 0;
	while (vlen > 0 && (ver[vlen - 1] == '\n' || ver[vlen - 1] == '\r')) {
		vlen--;
	}
	if (vlen == 0) {
		return;
	}
	if (vlen >= cap) {
		vlen = cap - 1;
	}
	snprintf(out, cap, "%.*s", (int)vlen, ptr(ver));
}

/* user@host via os_username + os_hostname. */
static void home_user_host_into(char *out, size_t cap) {
	char user[128] = {0};
	char host[256] = {0};
	if (out == NULL || cap == 0) {
		return;
	}
	*out = 0;
	pool p {
		auto (u, uok) = os_username(&p);
		if (uok && len(u) > 0) {
			snprintf(user, sizeof(user), "%.*s", (int)len(u), ptr(u));
		}
		auto (h, hok) = os_hostname(&p);
		if (hok && len(h) > 0) {
			snprintf(host, sizeof(host), "%.*s", (int)len(h), ptr(h));
		}
	}
	if (user[0] != 0 && host[0] != 0) {
		snprintf(out, cap, "%s@%s", user, host);
	} else if (user[0] != 0) {
		snprintf(out, cap, "%s", user);
	} else if (host[0] != 0) {
		snprintf(out, cap, "%s", host);
	}
}

/* clear() leaves a blank line 1; write into it instead of appending past it. */
static bool home_set_line1(Buffer *buf, const char *text) {
	if (buf == NULL || text == NULL) {
		return false;
	}
	Line *line = buf.line(1);
	if (line == NULL) {
		return false;
	}
	Location begin = { .line = 1, .offset = 0 };
	Location end = { .line = 1, .offset = line.byte_len() };
	return buf.replace_raw(begin, end, text, strlen(text), NULL);
}

static bool home_fill(Buffer *buf) {
	char ver[32] = {0};
	char title[64] = {0};
	char who[384] = {0};
	char heading[64] = {0};
	if (buf == NULL) {
		return false;
	}
	(void)state_prune();
	buf.clear();
	buf.set_file_name(str_empty());
	buf.lang_mode = LModeMarkdown;
	buf.soft_wrap = true;
	buf.is_changed = false;

	home_version_into(ver, sizeof(ver));
	if (ver[0] != 0) {
		snprintf(title, sizeof(title), "# jem (%s)", ver);
	} else {
		snprintf(title, sizeof(title), "# jem");
	}
	if (!home_set_line1(buf, title)) {
		return false;
	}
	if (buf.append_line("Welcome to a text editor written in %C in the microemacs tradition.") == NULL) {
		return false;
	}
	if (buf.append_line("") == NULL) {
		return false;
	}

	int nb = state_bookmark_count();
	snprintf(heading, sizeof(heading), "## Bookmarks (%d)", nb);
	if (buf.append_line(ranged(heading, strlen(heading))) == NULL) {
		return false;
	}
	if (nb == 0) {
		if (buf.append_line("No bookmarks yet — M-x bookmark-toggle") == NULL) {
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

	int nr = state_recent_count();
	snprintf(heading, sizeof(heading), "## Recent (%d)", nr);
	if (buf.append_line(ranged(heading, strlen(heading))) == NULL) {
		return false;
	}
	if (nr == 0) {
		if (buf.append_line("No recent files") == NULL) {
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

	if (buf.append_line("") == NULL) {
		return false;
	}
	if (buf.append_line("---") == NULL) {
		return false;
	}
	if (buf.append_line("Enter open · Esc+x commands · M-x home refresh") == NULL) {
		return false;
	}
	home_user_host_into(who, sizeof(who));
	if (who[0] != 0) {
		if (buf.append_line(ranged(who, strlen(who))) == NULL) {
			return false;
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
