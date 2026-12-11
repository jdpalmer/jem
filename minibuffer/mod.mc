// minibuffer — prompt editing state for Ask* flows.
#include "str"
#include "utf8"

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

enum MinibufLimits {
	MinibufCap = 1024,
	MinibufHistorySlots = 16
};

struct MinibufferState {
	bool active;
	char prompt[128];
	char text[MinibufCap];
	size_t len;
	size_t cursor;
	int kind; /* 0=string 1=yesno 2=filename */
	int history_pos; /* -1 = editing current; 0 = newest history entry */
	bool have_saved_edit;
	char saved_edit[MinibufCap];
};

static MinibufferState g_mb;
static char g_history[MinibufHistorySlots][MinibufCap];
static int g_history_count;

// minibuffer_history_add appends text to the global prompt history.
void minibuffer_history_add(const char *text) {
	int i = 1;
	if (text == NULL || *text == 0) {
		return;
	}
	if (g_history_count > 0 &&
		strcmp(g_history[g_history_count - 1], text) == 0) {
		return;
	}
	if (g_history_count >= (int)MinibufHistorySlots) {
		for (; i < (int)MinibufHistorySlots; i++) {
			memcpy(g_history[i - 1], g_history[i], MinibufCap);
		}
		g_history_count = (int)MinibufHistorySlots - 1;
	}
	snprintf(g_history[g_history_count], MinibufCap, "%s", text);
	g_history_count++;
}

int minibuffer_history_count() {
	return g_history_count;
}

const char *minibuffer_history_at(int newest_index) {
	/* newest_index 0 = most recent */
	if (newest_index < 0 || newest_index >= g_history_count) {
		return NULL;
	}
	int idx = g_history_count - 1 - newest_index;
	return g_history[idx];
}

bool minibuffer_active() {
	return g_mb.active;
}

void minibuffer_set_prompt(const char[..] prompt) {
	if (!g_mb.active) {
		return;
	}
	g_mb.prompt[0] = 0;
	if (len(prompt) == 0 || ptr(prompt) == NULL) {
		return;
	}
	(void)snprintf(g_mb.prompt, sizeof(g_mb.prompt), "%s", prompt);
}

void minibuffer_begin(const char[..] prompt, int kind) {
	memset(&g_mb, 0, sizeof(g_mb));
	g_mb.active = true;
	g_mb.kind = kind;
	g_mb.history_pos = -1;
	if (len(prompt) != 0 && ptr(prompt) != NULL) {
		(void)snprintf(g_mb.prompt, sizeof(g_mb.prompt), "%s", prompt);
	}
}

void minibuffer_cancel() {
	g_mb.active = false;
	g_mb.len = 0;
	g_mb.cursor = 0;
	g_mb.text[0] = 0;
	g_mb.history_pos = -1;
	g_mb.have_saved_edit = false;
}

void minibuffer_set_text(const char[..] s) {
	if (!g_mb.active) {
		return;
	}
	if (len(s) == 0 || ptr(s) == NULL) {
		g_mb.len = 0;
		g_mb.cursor = 0;
		g_mb.text[0] = 0;
		return;
	}
	size_t n = len(s);
	if (n >= (size_t)MinibufCap) {
		n = (size_t)MinibufCap - 1;
	}
	memcpy(g_mb.text, ptr(s), n);
	g_mb.text[n] = 0;
	g_mb.len = n;
	g_mb.cursor = n;
}

char *minibuffer_text() {
	return g_mb.text;
}

int minibuffer_kind() {
	return g_mb.kind;
}

// minibuffer_step_history: dir < 0 older, dir > 0 newer (jem.go StepHistory).
bool minibuffer_step_history(int dir) {
	if (!g_mb.active || g_history_count == 0) {
		return false;
	}
	if (dir < 0) {
		if (g_mb.history_pos + 1 >= g_history_count) {
			return false;
		}
		if (g_mb.history_pos < 0) {
			memcpy(g_mb.saved_edit, g_mb.text, MinibufCap);
			g_mb.have_saved_edit = true;
		}
		g_mb.history_pos++;
		{
			const char *entry = minibuffer_history_at(g_mb.history_pos);
			if (entry == NULL) {
				return false;
			}
			minibuffer_set_text(ranged(entry, strlen(entry)));
		}
		return true;
	}
	if (g_mb.history_pos < 0) {
		return false;
	}
	if (g_mb.history_pos == 0) {
		if (g_mb.have_saved_edit) {
			minibuffer_set_text(ranged(g_mb.saved_edit, strlen(g_mb.saved_edit)));
		} else {
			g_mb.len = 0;
			g_mb.cursor = 0;
			g_mb.text[0] = 0;
		}
		g_mb.history_pos = -1;
		g_mb.have_saved_edit = false;
		return true;
	}
	g_mb.history_pos--;
	{
		const char *entry = minibuffer_history_at(g_mb.history_pos);
		if (entry == NULL) {
			return false;
		}
		minibuffer_set_text(ranged(entry, strlen(entry)));
	}
	return true;
}

bool minibuffer_insert(uint32_t ch) {
	char utf[8] = {0};
	if (!g_mb.active) {
		return false;
	}
	if (ch < 32 || ch == 127) {
		return false;
	}
	int n = (int)utf8_encode_rune(ch, ranged(utf, 4));
	if (n == 0) {
		return false;
	}
	if (g_mb.len + (size_t)n >= (size_t)MinibufCap) {
		return false;
	}
	memmove(g_mb.text + g_mb.cursor + (size_t)n, g_mb.text + g_mb.cursor, g_mb.len - g_mb.cursor);
	memcpy(g_mb.text + g_mb.cursor, utf, n);
	g_mb.cursor = g_mb.cursor + (size_t)n;
	g_mb.len = g_mb.len + (size_t)n;
	g_mb.text[g_mb.len] = 0;
	return true;
}

bool minibuffer_insert_paste(const char[..] text) {
	size_t i = 0;
	if (!g_mb.active || len(text) == 0) {
		return false;
	}
	size_t insert_len = len(text);
	if (g_mb.len + insert_len >= (size_t)MinibufCap) {
		insert_len = (size_t)MinibufCap - g_mb.len - 1;
	}
	if (insert_len == 0) {
		return false;
	}
	memmove(g_mb.text + g_mb.cursor + insert_len,
		g_mb.text + g_mb.cursor, g_mb.len - g_mb.cursor);
	size_t written = 0;
	for (; i < insert_len; i++) {
		char ch = text[i];
		if (ch == '\r') {
			ch = '\n';
			if (i + 1 < insert_len && text[i + 1] == '\n') {
				i++;
			}
		} else if (ch == '\0') {
			continue;
		}
		g_mb.text[g_mb.cursor + written] = ch;
		written++;
	}
	if (written < insert_len) {
		/* Compact gap left for trailing bytes after skipped NULs / CRLF. */
		memmove(g_mb.text + g_mb.cursor + written,
			g_mb.text + g_mb.cursor + insert_len,
			g_mb.len - g_mb.cursor);
	}
	g_mb.cursor += written;
	g_mb.len += written;
	g_mb.text[g_mb.len] = 0;
	return true;
}

bool minibuffer_backspace() {
	if (!g_mb.active || g_mb.cursor == 0) {
		return false;
	}
	size_t i = ranged(g_mb.text, g_mb.len).prev_offset(g_mb.cursor);
	memmove(g_mb.text + i, g_mb.text + g_mb.cursor, g_mb.len - g_mb.cursor);
	g_mb.len = g_mb.len - (g_mb.cursor - i);
	g_mb.cursor = i;
	g_mb.text[g_mb.len] = 0;
	return true;
}

void minibuffer_format(char *out, size_t cap) {
	if (out == NULL || cap == 0) {
		return;
	}
	snprintf(out, cap, "%s%s", g_mb.prompt, g_mb.text);
}

/* Screen column of the edit point on the echo line (UTF-8 display columns). */
int minibuffer_cursor_col() {
	if (!g_mb.active) {
		return 0;
	}
	size_t plen = strlen(g_mb.prompt);
	size_t tlen = g_mb.cursor;
	if (tlen > g_mb.len) {
		tlen = g_mb.len;
	}
	return ranged(g_mb.prompt, plen).prefix_cols(plen) +
		ranged(g_mb.text, g_mb.len).prefix_cols(tlen);
}
