#include "utf8"
#include "minibuffer"

#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

static void check(bool value) {
	if (!value) {
		abort();
	}
}

int main() {
	char arrow_prompt[] = "→ ";
	char full[] = "→ [1/110] ";
	const char[..] ap = ranged(arrow_prompt, strlen(arrow_prompt));
	const char[..] fp = ranged(full, strlen(full));

	/* Byte length is 4 (3 for → + space); display columns must be 2. */
	check(strlen(arrow_prompt) == 4);
	check(ap.prefix_cols(strlen(arrow_prompt)) == 2);

	/* Full M-x style prompt: → + space + "[1/110] " = 2 + 8 = 10 cols. */
	check(fp.prefix_cols(strlen(full)) == 10);

	minibuffer_begin(ranged(arrow_prompt, strlen(arrow_prompt)), 0);
	check(minibuffer_cursor_col() == 2);
	minibuffer_cancel();
	return 0;
}
