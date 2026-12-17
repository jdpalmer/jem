// window/wrap.mc — soft-wrap segment math (word-aware, display-column based).
#include "buffer"
#include "term"
#include "utf8"

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

static size_t rune_display_w(uint32_t r, size_t col) {
	if (r == (uint32_t)'\t') {
		return 8 - (col % 8);
	}
	int w = utf8_rune_width(r);
	if (w <= 0) {
		return 1;
	}
	return w;
}

static bool is_wrap_space(uint32_t r) {
	return r == (uint32_t)' ' || r == (uint32_t)'\t';
}

/* Next segment start after seg_start. Returns line length when this is the last segment. */
static size_t wrap_next_break(Line *line, int width, size_t seg_start) {
	char[..] v = line.view();
	size_t n = len(v);
	if (width < 1) {
		width = 1;
	}
	if (seg_start >= n) {
		return n;
	}
	size_t col = 0;
	size_t i = seg_start;
	size_t last_break = seg_start; /* next-seg start after whitespace; seg_start = none */
	bool have_break = false;
	while (i < n) {
		auto (r, sz) = v.decode_rune(i);
		if (sz == 0) {
			break;
		}
		size_t w = rune_display_w(r, col);
		if (col + w > (size_t)width && col > 0) {
			if (have_break && last_break > seg_start) {
				return last_break;
			}
			return i;
		}
		if (is_wrap_space(r)) {
			last_break = i + sz;
			have_break = true;
		}
		col = col + w;
		i = i + sz;
	}
	return n;
}

int wrap_seg_count(Line *line, int width) {
	if (line == NULL) {
		return 1;
	}
	if (width < 1) {
		width = 1;
	}
	char[..] v = line.view();
	size_t n = len(v);
	if (n == 0) {
		return 1;
	}
	int segs = 0;
	size_t start = 0;
	while (start < n) {
		size_t next = wrap_next_break(line, width, start);
		segs++;
		if (next <= start) {
			/* ponytail: hard-break must advance; force one rune if stuck */
			auto (r, sz) = v.decode_rune(start);
			(void)r;
			if (sz == 0) {
				break;
			}
			start = start + sz;
		} else {
			start = next;
		}
	}
	if (segs < 1) {
		segs = 1;
	}
	return segs;
}

size_t wrap_seg_start(Line *line, int width, int seg) {
	if (line == NULL || seg <= 0) {
		return 0;
	}
	if (width < 1) {
		width = 1;
	}
	char[..] v = line.view();
	size_t n = len(v);
	size_t start = 0;
	int s = 0;
	while (start < n && s < seg) {
		size_t next = wrap_next_break(line, width, start);
		if (next <= start) {
			auto (r, sz) = v.decode_rune(start);
			(void)r;
			if (sz == 0) {
				return n;
			}
			start = start + sz;
		} else {
			start = next;
		}
		s++;
	}
	return start;
}

size_t wrap_seg_end(Line *line, int width, int seg) {
	if (line == NULL) {
		return 0;
	}
	size_t start = wrap_seg_start(line, width, seg);
	return wrap_next_break(line, width, start);
}

(int, int) wrap_loc_to_vpos(Line *line, int width, size_t offset) {
	if (line == NULL) {
		return (0, 0);
	}
	if (width < 1) {
		width = 1;
	}
	char[..] v = line.view();
	size_t n = len(v);
	if (offset > n) {
		offset = n;
	}
	int segs = wrap_seg_count(line, width);
	int seg = 0;
	for (; seg < segs - 1; seg++) {
		size_t end = wrap_seg_end(line, width, seg);
		if (offset < end) {
			break;
		}
	}
	size_t start = wrap_seg_start(line, width, seg);
	/* Column within segment: display cols from start to offset. */
	size_t col = 0;
	size_t i = start;
	size_t lim = offset;
	if (lim < start) {
		lim = start;
	}
	if (lim > n) {
		lim = n;
	}
	while (i < lim) {
		auto (r, sz) = v.decode_rune(i);
		if (sz == 0) {
			break;
		}
		col = col + rune_display_w(r, col);
		i = i + sz;
	}
	return (seg, (int)col);
}

size_t wrap_vpos_to_offset(Line *line, int width, int seg, int col) {
	if (line == NULL) {
		return 0;
	}
	if (width < 1) {
		width = 1;
	}
	if (seg < 0) {
		seg = 0;
	}
	int segs = wrap_seg_count(line, width);
	if (seg >= segs) {
		seg = segs - 1;
	}
	size_t start = wrap_seg_start(line, width, seg);
	size_t end = wrap_seg_end(line, width, seg);
	if (col <= 0) {
		return start;
	}
	/* Offset within [start, end] at display column col from segment start. */
	char[..] v = line.view();
	size_t i = start;
	size_t dcol = 0;
	while (i < end) {
		auto (r, sz) = v.decode_rune(i);
		if (sz == 0) {
			break;
		}
		size_t w = rune_display_w(r, dcol);
		if (dcol + w > (size_t)col) {
			return i;
		}
		dcol = dcol + w;
		i = i + sz;
	}
	return end;
}

/* Soft-wrap width: fill-column, capped by the visible content area. */
int wrap_content_width(Window *win) {
	if (win == NULL) {
		return 1;
	}
	int avail = term_cols() - window_gutter_width(win);
	if (avail < 1) {
		avail = 1;
	}
	int fill = 80;
	if (win.buffer != NULL && win.buffer.fill_col > 0) {
		fill = win.buffer.fill_col;
	}
	if (fill > avail) {
		fill = avail;
	}
	if (fill < 1) {
		fill = 1;
	}
	return fill;
}

bool window_soft_wrap(Window *win) {
	return win != NULL && win.buffer != NULL && win.buffer.soft_wrap;
}

/* Absolute visual row of (line, seg) from buffer start (0-based). */
int wrap_abs_vrow(Buffer *buf, int line, int seg, int width) {
	if (buf == NULL || line < 1) {
		return 0;
	}
	int abs = 0;
	int nlines = buf.line_count_i();
	int L = 1;
	for (; L < line && L <= nlines; L++) {
		Line *ln = buf.line(L);
		abs = abs + wrap_seg_count(ln, width);
	}
	if (seg < 0) {
		seg = 0;
	}
	return abs + seg;
}

/* Map absolute visual row to (line, seg). */
(int, int) wrap_abs_to_loc(Buffer *buf, int abs_vrow, int width) {
	if (buf == NULL) {
		return (1, 0);
	}
	if (abs_vrow < 0) {
		abs_vrow = 0;
	}
	int nlines = buf.line_count_i();
	if (nlines < 1) {
		return (1, 0);
	}
	int remaining = abs_vrow;
	int L = 1;
	for (; L <= nlines; L++) {
		Line *ln = buf.line(L);
		int segs = wrap_seg_count(ln, width);
		if (remaining < segs) {
			return (L, remaining);
		}
		remaining = remaining - segs;
	}
	Line *last = buf.line(nlines);
	int last_segs = wrap_seg_count(last, width);
	if (last_segs < 1) {
		last_segs = 1;
	}
	return (nlines, last_segs - 1);
}

/* Screen content row (0 .. height-1) → buffer line and segment. */
(int, int) wrap_screen_row_to_seg(Window *win, int row_in) {
	if (win == NULL || win.buffer == NULL) {
		return (1, 0);
	}
	int width = wrap_content_width(win);
	int top_abs = wrap_abs_vrow(win.buffer, win.top_line, win.top_vrow, width);
	return wrap_abs_to_loc(win.buffer, top_abs + row_in, width);
}

/* Cursor visual row within window content (0-based), or negative / >= height if off-screen. */
int wrap_cursor_row_in_window(Window *win) {
	if (win == NULL || win.buffer == NULL) {
		return 0;
	}
	int width = wrap_content_width(win);
	Line *line = win.buffer.line(win.cursor.line);
	auto (seg, col) = wrap_loc_to_vpos(line, width, win.cursor.offset);
	(void)col;
	int cur_abs = wrap_abs_vrow(win.buffer, win.cursor.line, seg, width);
	int top_abs = wrap_abs_vrow(win.buffer, win.top_line, win.top_vrow, width);
	return cur_abs - top_abs;
}

void wrap_set_top_abs(Window *win, int abs_vrow) {
	if (win == NULL || win.buffer == NULL) {
		return;
	}
	int width = wrap_content_width(win);
	auto (line, seg) = wrap_abs_to_loc(win.buffer, abs_vrow, width);
	win.top_line = line;
	win.top_vrow = seg;
	win.should_redraw = true;
}
