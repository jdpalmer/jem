#include "buffer"
#include "markring"

#include <stdbool.h>
#include <stdlib.h>

static void check(bool value) {
	if (!value) {
		abort();
	}
}

static void test_push_at_capacity() {
	Buffer *buf = buffer_new();
	check(buf != NULL);
	defer buf.free();
	buffer_set_current(buf);

	Location loc = { .line = 1, .offset = 0 };
	for (int n = 0; n < BufferMarkRingMax + 2; n++) {
		loc.offset = n;
		markring_push(loc);
	}
	check(markring_count() == BufferMarkRingMax);
	auto (top, ok) = markring_pop();
	check(ok);
	check(top.line == 1);
	check(top.offset == (size_t)(BufferMarkRingMax + 1));
}

int main() {
	test_push_at_capacity();
	return 0;
}
