// display/modeline.mc — Go-style modeline (jem.go renderModeline).
#include <stdio.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Root VERSION (no Make step); trailing newline stripped at display time. */
const char[..] app_version =
#embed "../VERSION"
;

static bool g_macro_recording;
static bool g_macro_present;
typedef bool (*DisplayBookmarkedFn)(const char[..] path);
static DisplayBookmarkedFn g_bookmarked_fn;

void display_set_macro_state(bool recording, bool present) {
	g_macro_recording = recording;
	g_macro_present = present;
}

void display_set_bookmarked_fn(DisplayBookmarkedFn fn) {
	g_bookmarked_fn = fn;
}

static void fit_buffer_name(const char[..] name, char[..] out) {
	size_t n = len(name);
	size_t cap = len(out);
	int max_cols = 16;
	if (cap == 0) {
		return;
	}
	out[0] = 0;
	if (n == 0 || ptr(name) == NULL) {
		return;
	}
	int col = 0;
	size_t at = 0;
	while (at < n) {
		auto (r, sz) = name.decode_rune(at);
		int w = 0;
		if (sz == 0) {
			break;
		}
		w = utf8_rune_width(r);
		if (w <= 0) {
			w = 1;
		}
		col += w;
		at += sz;
	}
	int width = col;
	if (width <= max_cols) {
		if (n >= cap) {
			n = cap - 1;
		}
		copy(out[0 .. n], name[0 .. n]);
		out[n] = 0;
		return;
	}
	size_t end = 0;
	{
		int budget = max_cols - 1;
		col = 0;
		at = 0;
		while (at < n) {
			auto (r, sz) = name.decode_rune(at);
			int w = 0;
			if (sz == 0) {
				break;
			}
			w = utf8_rune_width(r);
			if (w <= 0) {
				w = 1;
			}
			if (col + w > budget) {
				break;
			}
			col += w;
			at += sz;
			end = at;
		}
	}
	if (end + 4 >= cap) {
		if (cap > 4) {
			end = cap - 4;
		} else {
			end = 0;
		}
	}
	if (end > 0) {
		copy(out[0 .. end], name[0 .. end]);
	}
	out[end] = 0xE2;
	out[end + 1] = 0x80;
	out[end + 2] = 0xA6;
	out[end + 3] = 0;
}

static void put_ascii(int row, int *col, const char *s, TextStyle st) {
	int cols = term_cols();
	if (s == NULL || col == NULL) {
		return;
	}
	while (*s != 0 && *col < cols) {
		put_rune(&g_screen, row, *col, *s, st);
		(*col)++;
		s++;
	}
}

void paint_modeline(Window *win, int row) {
	TextStyle gut = style_gutter();
	TextStyle name_st = style_modeline_name();
	TextStyle dirty_st = style_modeline_dirty();
	char fitted[32] = {0};
	char pos[64] = {0};
	int col = 0;
	int pct = 0;
	int colno = 1;
	static char hint[] = "Esc+x = Commands";
	if (win == NULL || win.buffer == NULL || row < 0) {
		return;
	}
	if (row >= term_rows()) {
		row = term_rows() - 1;
	}
	int cols = term_cols();
	int hint_len = (int)strlen(hint);
	int gutter_w = window_gutter_width(win);
	int lineno = win.cursor.line;
	int tot = win.buffer.line_count_i();
	if (tot < 1) {
		tot = 1;
	}
	if (lineno >= tot) {
		pct = 100;
	} else if (tot > 0) {
		pct = (lineno * 100) / tot;
	}
	Line *cline = win.buffer.line(lineno);
	if (cline != NULL) {
		colno = (int)cline.display_col_at_offset(win.cursor.offset) + 1;
	}
	snprintf(pos, sizeof(pos), "%3d%% L%d C%d", pct, lineno, colno);
	const char[..] lang = mode_display_name(win.buffer.lang_mode);
	const char *eol = "LF";
	if (win.buffer.eol_mode == EModeCRLF) {
		eol = "CRLF";
	}
	if (len(win.buffer.name) > 0) {
		fit_buffer_name(win.buffer.name, fitted);
	} else {
		snprintf(fitted, sizeof(fitted), "[No File]");
	}
	int marker_col = gutter_w + 79 - win.h_scroll;
	int hint_col = cols - hint_len;

	if (win.buffer.is_changed) {
		put_rune(&g_screen, row, col, (uint32_t)'*', dirty_st);
	} else {
		put_rune(&g_screen, row, col, (uint32_t)' ', gut);
	}
	col++;
	if (win.buffer.notified_mtime_ns != 0) {
		put_rune(&g_screen, row, col, (uint32_t)'D', dirty_st);
	} else {
		put_rune(&g_screen, row, col, (uint32_t)' ', gut);
	}
	col++;
	if (g_macro_recording) {
		put_rune(&g_screen, row, col, (uint32_t)'m', dirty_st);
	} else if (g_macro_present) {
		put_rune(&g_screen, row, col, (uint32_t)'m', name_st);
	} else {
		put_rune(&g_screen, row, col, (uint32_t)' ', gut);
	}
	col++;
	if (markring_count() > 0) {
		put_rune(&g_screen, row, col, (uint32_t)'s', name_st);
	} else {
		put_rune(&g_screen, row, col, (uint32_t)' ', gut);
	}
	col++;
	put_rune(&g_screen, row, col, (uint32_t)'b', name_st);
	col++;
	{
		bool starred = false;
		if (g_bookmarked_fn != NULL && len(win.buffer.file_name) > 0) {
			starred = g_bookmarked_fn(win.buffer.file_name);
		}
		if (starred) {
			put_rune(&g_screen, row, col, 0x2605u, name_st); /* ★ */
		} else {
			put_rune(&g_screen, row, col, (uint32_t)' ', gut);
		}
		col++;
	}
	{
		char ver_label[64] = {0};
		const char[..] ver = app_version;
		size_t vlen = len(ver);
		while (vlen > 0 && (ver[vlen - 1] == '\n' || ver[vlen - 1] == '\r')) {
			vlen--;
		}
		snprintf(ver_label, sizeof(ver_label), "  jem %.*s | ", (int)vlen, ptr(ver));
		put_ascii(row, &col, ver_label, gut);
	}
	put_ascii(row, &col, fitted, name_st);
	put_ascii(row, &col, " | ", gut);
	put_ascii(row, &col, eol, gut);
	put_ascii(row, &col, " | ", gut);
	put_ascii(row, &col, ptr(lang), gut);
	{
		const char *git = git_modeline_text(win.buffer);
		if (git != NULL && *git != 0) {
			put_ascii(row, &col, " | ", gut);
			put_ascii(row, &col, git, name_st);
		}
	}
	put_ascii(row, &col, " | ", gut);
	put_ascii(row, &col, pos, gut);

	bool show_hint = col < hint_col;
	int pad_end = cols;
	if (show_hint) {
		pad_end = hint_col;
	}
	if (show_hint && marker_col >= hint_col) {
		marker_col = -1;
	}
	if (marker_col < pad_end && (marker_col < col || marker_col < gutter_w)) {
		marker_col = -1;
	}
	while (col < pad_end && col < cols) {
		uint32_t ch = (uint32_t)' ';
		if (col == marker_col) {
			ch = (uint32_t)'^';
		}
		put_rune(&g_screen, row, col, ch, gut);
		col++;
	}
	if (show_hint) {
		put_ascii(row, &col, hint, gut);
	}
	while (col < cols) {
		uint32_t ch = (uint32_t)' ';
		if (col == marker_col) {
			ch = (uint32_t)'^';
		}
		put_rune(&g_screen, row, col, ch, gut);
		col++;
	}
}
