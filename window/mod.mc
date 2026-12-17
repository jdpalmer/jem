// window — viewports, cursor motion, splits.
#include "buffer"
#include "term"
#include "utf8"

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

enum WindowLimits {
	WindowMax = 8,
	GoalColUnset = -1,
	SearchSpanMax = 256
};

struct SearchSpan {
	int line;
	size_t start;
	size_t end;
};

struct Window {
	Buffer *buffer;
	int top_line;
	int top_vrow; /* visual segment within top_line when soft_wrap */
	Location cursor;
	Location mark;
	ssize_t goal_col;
	int h_scroll;
	int screen_top_row;
	int height;
	bool should_redraw;
	bool should_update_mode_line;
	bool no_mode_line;
	bool did_move;
	bool did_edit;
	bool bottom_align;
	SearchSpan search_spans[SearchSpanMax];
	int search_span_count;
};

struct WindowState {
	Window *windows[WindowMax];
	size_t count;
	Window *current;
};

WindowState window_active;

void window_select([[retains]] Window *win) {
	if (win == NULL) {
		return;
	}
	Window *old = window_active.current;
	if (old != NULL && old != win) {
		old.should_update_mode_line = true;
	}
	window_active.current = win;
	buffer_set_current(win.buffer);
	win.should_redraw = true;
	win.should_update_mode_line = true;
}

Window *window_create() {
	if (window_active.count >= (size_t)WindowMax) {
		return NULL;
	}
	Window *win = calloc(1, sizeof(Window));
	if (win == NULL) {
		return NULL;
	}
	win.buffer = buffer_current();
	win.top_line = 1;
	win.top_vrow = 0;
	win.cursor.line = 1;
	win.cursor.offset = 0;
	win.mark.line = 0;
	win.mark.offset = 0;
	win.goal_col = GoalColUnset;
	win.should_redraw = true;
	win.should_update_mode_line = true;
	window_active.windows[window_active.count++] = win;
	return win;
}

void window_retile() {
	size_t n = window_active.count;
	size_t i = 0;
	int mode_lines = 0;
	int top = 0;
	if (n == 0) {
		return;
	}
	for (; i < n; i++) {
		if (window_active.windows[i] != NULL && !window_active.windows[i].no_mode_line) {
			mode_lines++;
		}
	}
	int usable = term_rows() - mode_lines;
	if (usable < 0) {
		usable = 0;
	}
	int base_rows = usable / (int)n;
	int extra = usable % (int)n;
	for (i = 0; i < n; i++) {
		Window *win = window_active.windows[i];
		int rows = base_rows;
		if (win == NULL) {
			continue;
		}
		if (extra > 0) {
			rows++;
			extra--;
		}
		win.screen_top_row = top;
		win.height = rows;
		win.should_redraw = true;
		win.should_update_mode_line = true;
		top = top + rows;
		if (!win.no_mode_line) {
			top++;
		}
	}
}

Window *window_current() {
	return window_active.current;
}

void (Window *win).save_state() {
	if (win.buffer == NULL) {
		return;
	}
	win.buffer.cursor = win.cursor;
	win.buffer.mark = win.mark;
}

// window_switch_buffer makes buf current in the active window (jem.go SwitchBuffer).
void window_switch_buffer([[retains]] Buffer *buf) {
	Window *cw = window_current();
	size_t i = 0;
	if (buf == NULL || cw == NULL) {
		return;
	}
	cw.save_state();
	buffer_set_current(buf);
	cw.buffer = buf;
	cw.should_update_mode_line = true;
	cw.should_redraw = true;
	cw.top_line = 1;
	cw.top_vrow = 0;
	cw.h_scroll = 0;
	for (; i < window_active.count; i++) {
		Window *win = window_active.windows[i];
		if (win != NULL && win != cw && win.buffer == buf) {
			cw.top_line = win.top_line;
			cw.top_vrow = win.top_vrow;
			cw.cursor = win.cursor;
			cw.mark = win.mark;
			cw.goal_col = win.goal_col;
			cw.h_scroll = win.h_scroll;
			return;
		}
	}
	if (buf.cursor.line >= 1) {
		cw.set_cursor(buf.cursor);
	} else {
		Location loc = { .line = 1, .offset = 0 };
		cw.set_cursor(loc);
	}
	cw.mark = buf.mark;
}

void window_replace_buffer(Buffer *old, [[retains]] Buffer *replacement) {
	size_t i = 0;
	if (old == NULL || replacement == NULL || old == replacement) {
		return;
	}
	for (; i < window_active.count; i++) {
		Window *win = window_active.windows[i];
		if (win == NULL || win.buffer != old) {
			continue;
		}
		win.buffer = replacement;
		win.cursor = replacement.cursor;
		win.mark = replacement.mark;
		win.top_line = 1;
		win.top_vrow = 0;
		win.h_scroll = 0;
		win.should_redraw = true;
		win.should_update_mode_line = true;
	}
}

int window_gutter_width(Window *win) {
	int digits = 1;
	if (win == NULL || win.buffer == NULL) {
		return 3;
	}
	int n = win.buffer.line_count_i();
	if (n < 1) {
		n = 1;
	}
	while (n >= 10) {
		digits++;
		n /= 10;
	}
	int width = digits + 2;
	int cols = term_cols();
	if (width >= cols) {
		width = cols - 1;
	}
	if (width < 3) {
		width = 3;
	}
	return width;
}

int window_content_row_offset(Window *win) {
	if (win == NULL || win.buffer == NULL || !win.bottom_align || win.height <= 0) {
		return 0;
	}
	int visible = win.buffer.line_count_i() - win.top_line + 1;
	if (visible < 0) {
		visible = 0;
	}
	if (visible >= win.height) {
		return 0;
	}
	return win.height - visible;
}

static void sync_goal_col(Window *win) {
	if (win == NULL || win.buffer == NULL) {
		return;
	}
	Line *line = win.buffer.line(win.cursor.line);
	if (line == NULL) {
		win.goal_col = 0;
		return;
	}
	if (window_soft_wrap(win)) {
		int width = wrap_content_width(win);
		auto (seg, col) = wrap_loc_to_vpos(line, width, win.cursor.offset);
		(void)seg;
		win.goal_col = col;
		return;
	}
	win.goal_col = (ssize_t)line.display_col_at_offset(win.cursor.offset);
}

static void ensure_goal_col(Window *win) {
	if (win == NULL || win.goal_col >= 0) {
		return;
	}
	sync_goal_col(win);
}

static void apply_goal_col(Window *win) {
	if (win == NULL || win.buffer == NULL) {
		return;
	}
	Line *line = win.buffer.line(win.cursor.line);
	if (line == NULL) {
		win.cursor.offset = 0;
		return;
	}
	if (win.goal_col < 0) {
		sync_goal_col(win);
	}
	if (window_soft_wrap(win)) {
		int width = wrap_content_width(win);
		auto (seg, col) = wrap_loc_to_vpos(line, width, win.cursor.offset);
		(void)col;
		win.cursor.offset = wrap_vpos_to_offset(line, width, seg, (int)win.goal_col);
		return;
	}
	win.cursor.offset = line.offset_at_display_col((size_t)win.goal_col);
}

static void mark_moved(Window *win) {
	win.did_move = true;
	win.should_redraw = true;
}

void (Window *win).set_cursor(Location loc) {
	win.cursor = loc;
	win.goal_col = GoalColUnset;
	mark_moved(win);
}

void (Window *win).move_vertical(int delta) {
	if (win.buffer == NULL || delta == 0) {
		return;
	}
	ensure_goal_col(win);
	if (!window_soft_wrap(win)) {
		int nlines = win.buffer.line_count_i();
		if (delta > 0) {
			if (win.cursor.line + delta <= nlines) {
				win.cursor.line = win.cursor.line + delta;
			} else {
				win.cursor.line = nlines;
			}
		} else {
			int n = -delta;
			if (win.cursor.line > n) {
				win.cursor.line = win.cursor.line - n;
			} else {
				win.cursor.line = 1;
			}
		}
		apply_goal_col(win);
		mark_moved(win);
		return;
	}
	int width = wrap_content_width(win);
	Line *line = win.buffer.line(win.cursor.line);
	auto (seg, col) = wrap_loc_to_vpos(line, width, win.cursor.offset);
	(void)col;
	int abs = wrap_abs_vrow(win.buffer, win.cursor.line, seg, width);
	int nlines = win.buffer.line_count_i();
	Line *last = win.buffer.line(nlines);
	int last_segs = wrap_seg_count(last, width);
	if (last_segs < 1) {
		last_segs = 1;
	}
	int max_abs = wrap_abs_vrow(win.buffer, nlines, last_segs - 1, width);
	int target = abs + delta;
	if (target < 0) {
		target = 0;
	}
	if (target > max_abs) {
		target = max_abs;
	}
	auto (tline, tseg) = wrap_abs_to_loc(win.buffer, target, width);
	win.cursor.line = tline;
	line = win.buffer.line(tline);
	win.cursor.offset = wrap_vpos_to_offset(line, width, tseg, (int)win.goal_col);
	mark_moved(win);
}

void (Window *win).move_forward_char(int n) {
	int i = 0;
	if (win.buffer == NULL || n <= 0) {
		return;
	}
	for (; i < n; i++) {
		Line *line = win.buffer.line(win.cursor.line);
		if (line != NULL && win.cursor.offset < line.byte_len()) {
			win.cursor.offset = line.view().next_offset(win.cursor.offset);
		} else if (win.cursor.line < win.buffer.line_count_i()) {
			win.cursor.line++;
			win.cursor.offset = 0;
		} else {
			break;
		}
	}
	sync_goal_col(win);
	mark_moved(win);
}

void (Window *win).move_backward_char(int n) {
	int i = 0;
	if (win.buffer == NULL || n <= 0) {
		return;
	}
	for (; i < n; i++) {
		Line *line = win.buffer.line(win.cursor.line);
		if (line != NULL && win.cursor.offset > 0) {
			win.cursor.offset = line.view().prev_offset(win.cursor.offset);
		} else if (win.cursor.line > 1) {
			win.cursor.line--;
			line = win.buffer.line(win.cursor.line);
			if (line != NULL) {
				win.cursor.offset = line.byte_len();
			} else {
				win.cursor.offset = 0;
			}
		} else {
			break;
		}
	}
	sync_goal_col(win);
	mark_moved(win);
}

static bool is_word_char(char b) {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_';
}

static Location forward_word_loc(Buffer *buf, Location loc) {
	if (buf == NULL) {
		return loc;
	}
	int nlines = buf.line_count_i();
	Line *line = buf.line(loc.line);
	if (line == NULL) {
		return loc;
	}
	char[..] v = line.view();
	size_t off = loc.offset;
	if (off >= len(v)) {
		if (loc.line >= nlines) {
			loc.offset = line.byte_len();
			return loc;
		}
		loc.line++;
		off = 0;
	} else {
		while (off < len(v) && !is_word_char(v[off])) {
			off++;
		}
	}
	while (loc.line <= nlines) {
		line = buf.line(loc.line);
		if (line == NULL) {
			return loc;
		}
		v = line.view();
		while (off < len(v) && !is_word_char(v[off])) {
			off++;
		}
		if (off < len(v)) {
			while (off < len(v) && is_word_char(v[off])) {
				off++;
			}
			loc.offset = off;
			return loc;
		}
		if (loc.line >= nlines) {
			loc.offset = 0;
			return loc;
		}
		loc.line++;
		off = 0;
	}
	loc.line = nlines;
	loc.offset = 0;
	return loc;
}

static Location backward_word_loc(Buffer *buf, Location loc) {
	if (buf == NULL) {
		return loc;
	}
	if (loc.line == 1 && loc.offset == 0) {
		return loc;
	}
	Line *line = buf.line(loc.line);
	if (line == NULL) {
		return loc;
	}
	char[..] v = line.view();
	size_t off = loc.offset;
	if (off == 0) {
		if (loc.line > 1) {
			loc.line--;
			line = buf.line(loc.line);
			if (line != NULL) {
				v = line.view();
				off = len(v);
			} else {
				off = 0;
			}
		} else {
			return loc;
		}
	}
	while (off > 0) {
		size_t prev = v.prev_offset(off);
		char b = 0;
		if (prev == off) {
			off--;
		} else {
			off = prev;
		}
		if (off < len(v)) {
			b = v[off];
		}
		if (is_word_char(b) || off == 0) {
			break;
		}
	}
	while (off > 0 && !is_word_char(v[off - 1])) {
		off--;
	}
	while (off > 0 && is_word_char(v[off - 1])) {
		off--;
	}
	loc.offset = off;
	return loc;
}

void (Window *win).move_forward_word(int n) {
	int i = 0;
	if (win.buffer == NULL || n <= 0) {
		return;
	}
	for (; i < n; i++) {
		win.cursor = forward_word_loc(win.buffer, win.cursor);
	}
	sync_goal_col(win);
	mark_moved(win);
}

void (Window *win).move_backward_word(int n) {
	int i = 0;
	if (win.buffer == NULL || n <= 0) {
		return;
	}
	for (; i < n; i++) {
		win.cursor = backward_word_loc(win.buffer, win.cursor);
	}
	sync_goal_col(win);
	mark_moved(win);
}

void (Window *win).move_bol() {
	win.cursor.offset = 0;
	sync_goal_col(win);
	mark_moved(win);
}

void (Window *win).move_eol() {
	if (win.buffer == NULL) {
		return;
	}
	Line *line = win.buffer.line(win.cursor.line);
	if (line != NULL) {
				win.cursor.offset = line.byte_len();
			} else {
				win.cursor.offset = 0;
			}
	sync_goal_col(win);
	mark_moved(win);
}

void (Window *win).ensure_visible() {
	if (win.height <= 0) {
		return;
	}
	if (!window_soft_wrap(win)) {
		win.top_vrow = 0;
		if (win.cursor.line < win.top_line) {
			win.top_line = win.cursor.line;
			win.should_redraw = true;
		}
		int bottom = win.top_line + win.height - 1;
		if (win.cursor.line > bottom) {
			win.top_line = win.cursor.line - win.height + 1;
			if (win.top_line < 1) {
				win.top_line = 1;
			}
			win.should_redraw = true;
		}
		return;
	}
	int width = wrap_content_width(win);
	Line *line = win.buffer.line(win.cursor.line);
	auto (seg, col) = wrap_loc_to_vpos(line, width, win.cursor.offset);
	(void)col;
	int cur_abs = wrap_abs_vrow(win.buffer, win.cursor.line, seg, width);
	int top_abs = wrap_abs_vrow(win.buffer, win.top_line, win.top_vrow, width);
	if (cur_abs < top_abs) {
		wrap_set_top_abs(win, cur_abs);
		return;
	}
	int bottom_abs = top_abs + win.height - 1;
	if (cur_abs > bottom_abs) {
		wrap_set_top_abs(win, cur_abs - win.height + 1);
	}
}

bool window_split() {
	Window *cur = window_current();
	if (cur == NULL) {
		return false;
	}
	Window *nw = window_create();
	if (nw == NULL) {
		return false;
	}
	nw.buffer = cur.buffer;
	nw.cursor = cur.cursor;
	nw.mark = cur.mark;
	nw.top_line = cur.top_line;
	nw.top_vrow = cur.top_vrow;
	window_retile();
	window_select(nw);
	return true;
}

bool window_only() {
	Window *cur = window_current();
	size_t i = 0;
	if (cur == NULL) {
		return false;
	}
	for (; i < window_active.count; i++) {
		if (window_active.windows[i] != cur) {
			free(window_active.windows[i]);
		}
	}
	window_active.windows[0] = cur;
	window_active.count = 1;
	window_retile();
	return true;
}

bool window_delete() {
	Window *cur = window_current();
	if (cur == NULL || window_active.count <= (size_t)1) {
		return false;
	}
	for (size_t i = 0; i < window_active.count; i++) {
		if (window_active.windows[i] == cur) {
			free(cur);
			for (size_t j = i; j + 1 < window_active.count; j++) {
				window_active.windows[j] = window_active.windows[j + 1];
			}
			window_active.count--;
			window_active.windows[window_active.count] = NULL;
			{
				size_t sel = 0;
				if (i != 0) {
					sel = i - 1;
				}
				window_select(window_active.windows[sel]);
			}
			window_retile();
			return true;
		}
	}
	return false;
}

bool window_next() {
	size_t i = 0;
	if (window_active.count <= (size_t)1) {
		return false;
	}
	for (; i < window_active.count; i++) {
		if (window_active.windows[i] == window_active.current) {
			window_select(window_active.windows[(i + 1) % window_active.count]);
			return true;
		}
	}
	return false;
}

/* Remap sticky window positions after buf replace; clear ephemeral search spans. */
void window_remap_after_edit(Buffer *buf, Location begin, Location end, Location new_end) {
	size_t i = 0;
	if (buf == NULL) {
		return;
	}
	int nlines = buf.line_count_i();
	if (nlines < 1) {
		nlines = 1;
	}
	for (; i < window_active.count; i++) {
		Window *w = window_active.windows[i];
		if (w == NULL || w.buffer != buf) {
			continue;
		}
		location_remap_replace(&w.cursor, begin, end, new_end);
		location_remap_replace(&w.mark, begin, end, new_end);
		buffer_clamp_location(buf, &w.cursor);
		buffer_clamp_location(buf, &w.mark);
		if (w.top_line > nlines) {
			w.top_line = nlines;
			w.top_vrow = 0;
		}
		if (w.top_line < 1) {
			w.top_line = 1;
			w.top_vrow = 0;
		}
		if (w.top_vrow < 0) {
			w.top_vrow = 0;
		}
		if (window_soft_wrap(w)) {
			Line *tl = buf.line(w.top_line);
			int segs = wrap_seg_count(tl, wrap_content_width(w));
			if (segs < 1) {
				segs = 1;
			}
			if (w.top_vrow >= segs) {
				w.top_vrow = segs - 1;
			}
		} else {
			w.top_vrow = 0;
		}
		if (w.search_span_count > 0) {
			w.search_span_count = 0;
			w.should_redraw = true;
		}
	}
}

void window_init() {
	memset(&window_active, 0, sizeof(window_active));
	Window *win = window_create();
	if (win != NULL) {
		window_select(win);
		window_retile();
	}
	/* Default sticky remap; runtime may replace with a wider after-edit hook. */
	buffer_set_after_edit(window_remap_after_edit);
}

static int windows_showing(Buffer *buf) {
	size_t i = 0;
	int n = 0;
	if (buf == NULL) {
		return 0;
	}
	for (; i < window_active.count; i++) {
		if (window_active.windows[i] != NULL && window_active.windows[i].buffer == buf) {
			n++;
		}
	}
	return n;
}

static bool text_has_nl(const char *text, size_t n) {
	if (text == NULL) {
		return false;
	}
	const char[..] bytes = ranged(text, n);
	for (auto c : bytes) {
		if (c == '\n') {
			return true;
		}
	}
	return false;
}

/* jem.go NoteBufferEditOnWindows: structural / multi-window edits redraw; else DidEdit. */
static void note_buffer_edit(Buffer *buf, bool structural, bool was_changed) {
	size_t i = 0;
	if (buf == NULL) {
		return;
	}
	int showing = windows_showing(buf);
	bool redraw = structural || showing != 1;
	for (; i < window_active.count; i++) {
		Window *w = window_active.windows[i];
		if (w == NULL || w.buffer != buf) {
			continue;
		}
		if (redraw) {
			w.should_redraw = true;
		} else {
			w.did_edit = true;
		}
		if (!was_changed) {
			w.should_update_mode_line = true;
		}
	}
}

bool (Window *win).set_text(Location begin, Location end, const char *text, size_t n) {
	Location new_end = {0};
	if (win.buffer == NULL) {
		return false;
	}
	bool was_changed = win.buffer.is_changed;
	bool structural = begin.line != end.line || text_has_nl(text, n);
	bool ok = win.buffer.replace_raw(begin, end, text, n, &new_end);
	if (!ok) {
		return false;
	}
	/* Point follows the edit; sticky remap (nil insertion-type) would leave it. */
	win.cursor = new_end;
	win.goal_col = GoalColUnset;
	note_buffer_edit(win.buffer, structural, was_changed);
	win.ensure_visible();
	return true;
}

void window_clear_search_spans(Window *win) {
	if (win == NULL || win.search_span_count == 0) {
		return;
	}
	win.search_span_count = 0;
	win.should_redraw = true;
}

void window_set_search_spans(Window *win, SearchSpan *spans, int n) {
	int i = 0;
	if (win == NULL) {
		return;
	}
	if (n < 0) {
		n = 0;
	}
	if (n > (int)SearchSpanMax) {
		n = SearchSpanMax;
	}
	win.search_span_count = n;
	{
		SearchSpan[..] src = ranged(spans != NULL ? spans : (SearchSpan *)0, (size_t)n);
		for (; i < n; i++) {
			win.search_spans[i] = src[i];
		}
	}
	win.should_redraw = true;
}
