#include "buffer"
#include "window"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

static void check(bool value) {
	if (!value) {
		abort();
	}
}

static Line *line1(Buffer *buf, const char *text) {
	Location at = { .line = 1, .offset = 0 };
	Location end = {0};
	check(buf.insert_text(at, text, strlen(text), &end));
	return buf.line(1);
}

static void test_short_line() {
	Buffer *buf = buffer_new();
	defer buf.free();
	Line *ln = line1(buf, "hello");
	check(wrap_seg_count(ln, 80) == 1);
	check(wrap_seg_start(ln, 80, 0) == 0);
	check(wrap_seg_end(ln, 80, 0) == 5);
}

static void test_hard_break() {
	Buffer *buf = buffer_new();
	defer buf.free();
	/* 10 chars, width 4 → segments of 4,4,2 */
	Line *ln = line1(buf, "abcdefghij");
	check(wrap_seg_count(ln, 4) == 3);
	check(wrap_seg_start(ln, 4, 0) == 0);
	check(wrap_seg_end(ln, 4, 0) == 4);
	check(wrap_seg_start(ln, 4, 1) == 4);
	check(wrap_seg_end(ln, 4, 1) == 8);
	check(wrap_seg_start(ln, 4, 2) == 8);
	check(wrap_seg_end(ln, 4, 2) == 10);
}

static void test_word_break() {
	Buffer *buf = buffer_new();
	defer buf.free();
	/* "hello world" width 8 → break after "hello " */
	Line *ln = line1(buf, "hello world");
	check(wrap_seg_count(ln, 8) == 2);
	check(wrap_seg_end(ln, 8, 0) == 6); /* after space */
	check(wrap_seg_start(ln, 8, 1) == 6);
	check(wrap_seg_end(ln, 8, 1) == 11);
}

static void test_tab_width() {
	Buffer *buf = buffer_new();
	defer buf.free();
	/* tab alone is 8 cols; width 4 → hard break still one rune per overflow after first */
	Line *ln = line1(buf, "\thello");
	/* tab takes 8 cols > 4, but col==0 so first rune always fits on its own row */
	check(wrap_seg_count(ln, 4) >= 2);
	size_t end0 = wrap_seg_end(ln, 4, 0);
	check(end0 == 1); /* tab alone on first segment */
	check(wrap_seg_start(ln, 4, 1) == 1);
}

static void test_loc_vpos_roundtrip() {
	Buffer *buf = buffer_new();
	defer buf.free();
	Line *ln = line1(buf, "abcdefghij");
	int width = 4;
	int segs = wrap_seg_count(ln, width);
	for (int seg = 0; seg < segs; seg++) {
		size_t start = wrap_seg_start(ln, width, seg);
		size_t end = wrap_seg_end(ln, width, seg);
		auto (s0, c0) = wrap_loc_to_vpos(ln, width, start);
		check(s0 == seg);
		check(c0 == 0);
		size_t off = wrap_vpos_to_offset(ln, width, seg, 0);
		check(off == start);
		if (end > start) {
			auto (s1, c1) = wrap_loc_to_vpos(ln, width, end - 1);
			(void)c1;
			check(s1 == seg);
			size_t back = wrap_vpos_to_offset(ln, width, s1, c1);
			check(back == end - 1 || back <= end);
		}
	}
	/* offset at segment boundary belongs to next seg */
	auto (sb, cb) = wrap_loc_to_vpos(ln, width, 4);
	(void)cb;
	check(sb == 1);
}

int main() {
	test_short_line();
	test_hard_break();
	test_word_break();
	test_tab_width();
	test_loc_vpos_roundtrip();
	return 0;
}
