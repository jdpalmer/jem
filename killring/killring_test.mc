#include "killring"
#include "clipboard"

#include <stdbool.h>
#include <stdlib.h>

static void check(bool value) {
	if (!value) {
		abort();
	}
}

int main() {
	char sample[] = "killring-clipboard-check";
	killring_kill(ranged(sample, sizeof(sample) - 1));
	check(killring_in_sequence());
	if (clipboard_native_ready()) {
		check(!killring_clipboard_dirty());
	}
	return 0;
}
