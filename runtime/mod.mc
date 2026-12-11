// runtime — command loop, keybindings, listeners, config, macros.
#include "event"
#include "buffer"
#include "window"
#include "term"
#include "display"
#include "file"
#include "fnpick"
#include "killring"
#include "markring"
#include "minibuffer"
#include "search"
#include "register"
#include "mode"
#include "job"
#include "tags"
#include "rpc"
#include "json"
#include "os"
#include "fs"
#include "path"
#include "str"
#include "utf8"
#include "crash"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <unistd.h>

typedef bool (*CommandFn)(bool f, int n);

struct Command {
	const char[..] name;
	CommandFn fn;
	const char[..] doc;
};

struct KeyBind {
	uint32_t key;
	CommandFn fn;
};

enum ListenerKind {
	ListenerNone = 0,
	ListenerUniversal = 1,
	ListenerIsearch = 2,
	ListenerReplace = 3,
	ListenerAskString = 4,
	ListenerAskYesNo = 5,
	ListenerCtlx = 6,
	ListenerMx = 7, /* fuzzy command palette (M-x) */
	ListenerUseBuffer = 8,
	ListenerTagPicker = 9,
	ListenerQuote = 10, /* C-q: insert next key literally */
	ListenerAskChoose = 11, /* horizontal LF/CRLF (etc.) choose */
	ListenerKillBuffer = 12, /* fuzzy kill-buffer */
	ListenerDescribeCommand = 13,
	ListenerVarFuzzy = 14, /* set/describe variable name pick */
	ListenerAskFilename = 15 /* fuzzy find/read/write-file */
};

enum AskStringKind {
	AskFindFile = 0,
	AskWriteFile = 1,
	AskReadFile = 2,
	AskGotoLine = 3,
	AskGrep = 4,
	AskCompile = 5,
	AskGotoTag = 6,
	AskCopyRegister = 7,
	AskInsertRegister = 8,
	AskSetVariableValue = 9,
	AskSearchForward = 10,
	AskSearchBackward = 11,
	AskSpawn = 12,
	AskAgent = 13
};

enum AskYesNoKind {
	AskYesQuit = 0,
	AskYesRevert = 1,
	AskYesKillBuffer = 2,
	AskYesDeleteFile = 3,
	AskYesDiskRevert = 4, /* file changed on disk; revert dirty buffer */
	AskYesOverwrite = 5 /* file changed on disk; overwrite on save */
};

enum VarFuzzyKind {
	VarFuzzySet = 0,
	VarFuzzyDescribe = 1
};

struct PromptListener {
	ListenerKind kind;
	int universal_n;
	bool universal_f;
	char ask_buf[512];
	int ask_phase; /* replace: 0=needle 1=replacement 2=confirm */
	uint64_t rpc_prompt_id; /* remote interactive prompt; 0 = local only */
};

enum {
	MaxKeyBinds = 256,
	MaxCommands = 256,
	MaxListeners = 16
};

struct App {
	bool running;
	bool dispatching;
	PromptListener listeners[MaxListeners];
	int listener_top;
	/* macro */
	bool macro_recording;
	bool macro_playing;
	Event macro_tape[256];
	int macro_len;
	int macro_pos;
	/* config / editor variables */
	bool auto_indent;
	bool auto_revert_mode;
	int fill_col;
	IndentConfig indent;
	bool whitespace_cleanup;
};

App g_app;

static KeyBind g_binds[MaxKeyBinds];
static int g_bind_count;
Command g_cmds[MaxCommands];
int g_cmd_count;
static bool g_escape_pending;

/* Map raw bytes to editor keys (jem.go/display.DecodeKeyChar). */
static uint32_t decode_key_char(uint32_t key) {
	if (key == (uint32_t)'\t') {
		return TermKeyTab;
	}
	if (key == (uint32_t)'\r' || key == (uint32_t)'\n') {
		return TermKeyEnter;
	}
	if (key == 0x1B) {
		return 0x1B;
	}
	if (key == 0) {
		return TermCTL | (uint32_t)' ';
	}
	if (key >= (uint32_t)0x01 && key <= (uint32_t)0x1F) {
		return TermCTL | (key + (uint32_t)'@');
	}
	return key;
}

/* Esc-as-Meta: lowercase letters become META|Upper (jem.go ApplyMetaPrefixToKey). */
static uint32_t apply_meta_prefix(uint32_t k) {
	if ((k & TermKeyMask) == 0 && k >= (uint32_t)'a' && k <= (uint32_t)'z') {
		return TermMETA | (k - ((uint32_t)'a' - (uint32_t)'A'));
	}
	return k | TermMETA;
}

/* Kitty Alt+letter reports lowercase; bindings use META|'X'. */
static uint32_t normalize_meta_case(uint32_t k) {
	uint32_t base = k & ~TermKeyMask;
	if ((k & TermMETA) != 0 && base >= (uint32_t)'a' && base <= (uint32_t)'z') {
		return (k & TermKeyMask) | (base - ((uint32_t)'a' - (uint32_t)'A'));
	}
	return k;
}

/* Compose Esc-as-Meta / normalize; returns false if key is held as meta prefix. */
static bool prepare_editor_key(uint32_t raw, uint32_t *out_key) {
	uint32_t k = decode_key_char(raw);
	if (g_escape_pending) {
		g_escape_pending = false;
		display_set_echo("");
		*out_key = normalize_meta_case(apply_meta_prefix(k));
		return true;
	}
	if (k == 0x1B) {
		/* Esc quits prompts; otherwise start M- chord (jem.go decodeAndDeliver). */
		if (minibuffer_active() || g_app.listener_top > 0) {
			*out_key = 0x1B;
			return true;
		}
		g_escape_pending = true;
		display_set_echo("ESC");
		return false;
	}
	*out_key = normalize_meta_case(k);
	return true;
}

static void bind_key(uint32_t key, CommandFn fn) {
	if (g_bind_count >= MaxKeyBinds) {
		fprintf(stderr, "jem: keybinding table full (%d)\n", MaxKeyBinds);
		display_set_echo("[keybinding table full]");
		return;
	}
	g_binds[g_bind_count].key = key;
	g_binds[g_bind_count].fn = fn;
	g_bind_count++;
}

static void reg_cmd(const char[..] name, CommandFn fn) {
	if (g_cmd_count >= MaxCommands) {
		fprintf(stderr, "jem: command table full (%d)\n", MaxCommands);
		display_set_echo("[command table full]");
		return;
	}
	g_cmds[g_cmd_count].name = name;
	g_cmds[g_cmd_count].fn = fn;
	g_cmds[g_cmd_count].doc = "";
	g_cmd_count++;
}

static void reg_cmd_doc(const char[..] name, CommandFn fn, const char[..] doc) {
	if (g_cmd_count >= MaxCommands) {
		fprintf(stderr, "jem: command table full (%d)\n", MaxCommands);
		display_set_echo("[command table full]");
		return;
	}
	g_cmds[g_cmd_count].name = name;
	g_cmds[g_cmd_count].fn = fn;
	g_cmds[g_cmd_count].doc = doc;
	g_cmd_count++;
}

Command *find_cmd_entry(const char *name) {
	int i = 0;
	char want[128] = {0};
	size_t wi = 0;
	size_t ni = 0;
	if (name == NULL) {
		return NULL;
	}
	/* Normalize: lower-case, '_' → '-' so Go-style names also match. */
	{
		const char[..] nv = ranged(name, strlen(name));
		for (; ni < len(nv) && wi + 1 < sizeof(want); ni++) {
			char c = nv[ni];
			if (c >= 'A' && c <= 'Z') {
				c = (char)(c + ('a' - 'A'));
			} else if (c == '_') {
				c = '-';
			}
			want[wi++] = c;
		}
	}
	want[wi] = 0;
	for (; i < g_cmd_count; i++) {
		char have[128] = {0};
		const char[..] nm = g_cmds[i].name;
		size_t n = len(nm);
		if (ptr(nm) == NULL) {
			continue;
		}
		size_t j = 0;
		for (; j < n && j + 1 < sizeof(have); j++) {
			char c = nm[j];
			if (c >= 'A' && c <= 'Z') {
				c = (char)(c + ('a' - 'A'));
			} else if (c == '_') {
				c = '-';
			}
			have[j] = c;
		}
		have[j] = 0;
		if (strcmp(have, want) == 0) {
			return &g_cmds[i];
		}
	}
	return NULL;
}

static CommandFn find_cmd(const char *name) {
	Command *c = find_cmd_entry(name);
	if (c == NULL) {
		return NULL;
	}
	return c.fn;
}

static CommandFn find_bind(uint32_t key) {
	int i = 0;
	for (; i < g_bind_count; i++) {
		if (g_binds[i].key == key) {
			return g_binds[i].fn;
		}
	}
	return NULL;
}

// runtime_rebind sets or clears a key binding (fn NULL unbinds).
void runtime_rebind(uint32_t key, CommandFn fn) {
	int i = 0;
	for (; i < g_bind_count; i++) {
		if (g_binds[i].key != key) {
			continue;
		}
		if (fn == NULL) {
			int j = i;
			for (; j + 1 < g_bind_count; j++) {
				g_binds[j] = g_binds[j + 1];
			}
			g_bind_count--;
			return;
		}
		g_binds[i].fn = fn;
		return;
	}
	if (fn != NULL) {
		bind_key(key, fn);
	}
}

CommandFn runtime_find_cmd(const char *name) {
	return find_cmd(name);
}

CommandFn runtime_find_bind(uint32_t key) {
	return find_bind(key);
}

void push_listener(ListenerKind kind) {
	if (g_app.listener_top >= MaxListeners) {
		fprintf(stderr, "jem: listener stack full (%d)\n", MaxListeners);
		display_set_echo("[listener stack full]");
		return;
	}
	PromptListener *L = &g_app.listeners[g_app.listener_top++];
	memset(L, 0, sizeof(*L));
	L.kind = kind;
}

void pop_listener() {
	if (g_app.listener_top > 0) {
		g_app.listener_top--;
	}
}

PromptListener *top_listener() {
	if (g_app.listener_top == 0) {
		return NULL;
	}
	return &g_app.listeners[g_app.listener_top - 1];
}

static bool any_unsaved() {
	for (auto b : buffer_all) {
		if (b != NULL && b.is_changed && !b.is_scratch()) {
			return true;
		}
	}
	return false;
}

/* ---- commands ------------------------------------------------------------ */

bool cmd_forward_char(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w != NULL) {
		w.move_forward_char(n);
	}
	return true;
}

bool cmd_backward_char(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w != NULL) {
		w.move_backward_char(n);
	}
	return true;
}

bool cmd_next_line(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w != NULL) {
		w.move_vertical(n);
	}
	return true;
}

bool cmd_prev_line(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w != NULL) {
		w.move_vertical(-n);
	}
	return true;
}

bool cmd_forward_word(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w != NULL) {
		w.move_forward_word(n);
	}
	return true;
}

bool cmd_backward_word(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w != NULL) {
		w.move_backward_word(n);
	}
	return true;
}

bool cmd_forward_page(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w == NULL) {
		return true;
	}
	int page = w.height;
	if (page > 2) {
		page = w.height - 2;
	} else {
		page = 1;
	}
	return cmd_next_line(false, page * n);
}

bool cmd_backward_page(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (w == NULL) {
		return true;
	}
	int page = w.height;
	if (page > 2) {
		page = w.height - 2;
	} else {
		page = 1;
	}
	return cmd_prev_line(false, page * n);
}

bool cmd_beginning_of_line(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w != NULL) {
		w.move_bol();
	}
	return true;
}

bool cmd_end_of_line(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w != NULL) {
		w.move_eol();
	}
	return true;
}

bool cmd_self_insert(bool f, int n) {
	(void)f;
	(void)n;
	/* actual char comes from dispatch via pending — use last key in static */
	return true;
}

static uint32_t g_pending_insert;

bool cmd_insert_pending(bool f, int n) {
	Window *w = window_current();
	char utf[8] = {0};
	uint32_t ch = g_pending_insert;
	(void)f;
	if (w == NULL || ch < 32) {
		return true;
	}
	if (n < 1) {
		n = 1;
	}
	int len = (int)utf8_encode_rune(ch, ranged(utf, 4));
	if (len == 0) {
		return true;
	}
	Location at = w.cursor;
	buffer_undo.begin_command(w.buffer, at);
	while (n-- > 0) {
		if (!w.set_text(w.cursor, w.cursor, utf, len)) {
			break;
		}
		buffer_undo.record_edit(UndoInsert, at, utf, len);
		at = w.cursor;
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_newline(bool f, int n) {
	Window *w = window_current();
	char nl = '\n';
	(void)f;
	if (w == NULL) {
		return true;
	}
	if (n < 1) {
		n = 1;
	}
	buffer_undo.begin_command(w.buffer, w.cursor);
	while (n-- > 0) {
		Location at = w.cursor;
		if (!w.set_text(w.cursor, w.cursor, &nl, 1)) {
			break;
		}
		buffer_undo.record_edit(UndoInsert, at, &nl, 1);
	}
	buffer_undo.end_command();
	return true;
}

/* Mode-aware newline+indent (jem.go CmdModeNewlineAndIndent). */
bool cmd_newline_and_indent(bool f, int n) {
	Buffer *b = buffer_current();
	(void)f;
	if (b != NULL && len(b.name) > 0) {
		if (b.name.eq("*grep*") || b.name.eq("*compile*") || b.name.eq("*home*")) {
			return job_visit_at_point();
		}
		if (b.name.eq("*tags*") ||
			b.name.eq("*describe*")) {
			return tags_visit_at_point();
		}
	}
	if (!g_app.auto_indent) {
		return cmd_newline(false, n);
	}
	return mode_newline_and_indent(false, n);
}

bool cmd_indent_line(bool f, int n) {
	return mode_indent_line(f, n);
}

bool cmd_close_brace(bool f, int n) {
	return mode_close_brace(f, n);
}

bool cmd_open_line(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (w == NULL) {
		return true;
	}
	if (n < 0) {
		return false;
	}
	if (n == 0) {
		return true;
	}
	if (!cmd_newline(false, n)) {
		return false;
	}
	return cmd_backward_char(false, n);
}

char *region_text(Window *w, Location a, Location b, size_t *out_n) {
	Location begin = a;
	Location end = b;
	if (w == NULL || w.buffer == NULL) {
		return NULL;
	}
	if (begin.line > end.line || (begin.line == end.line && begin.offset > end.offset)) {
		Location t = begin;
		begin = end;
		end = t;
	}
	auto (got, got_n, got_ok) = w.buffer.get_text(begin, end);
	bool ok = got_ok;
	char *data = got;
	size_t n = got_n;
	if (!ok) {
		return NULL;
	}
	if (out_n != NULL) {
		*out_n = n;
	}
	/* Empty range: get_text may return NULL with ok; callers treat as empty. */
	if (data == NULL && n == 0) {
		data = malloc(1);
		if (data == NULL) {
			return NULL;
		}
		{
			char[..] z = ranged(data, 1);
			z[0] = 0;
		}
	}
	return data;
}

static bool delete_range_undo(Window *w, Location begin, Location end, bool kill) {
	size_t tlen = 0;
	Location lo = begin;
	Location hi = end;
	if (w == NULL) {
		return false;
	}
	if (begin.line > end.line || (begin.line == end.line && begin.offset > end.offset)) {
		lo = end;
		hi = begin;
	}
	if (lo.line == hi.line && lo.offset == hi.offset) {
		return false;
	}
	pool p {
		char[..] tv = {0};
		char *text = region_text(w, lo, hi, &tlen);
		if (text != NULL) {
			if (!p.copy(&tv, ranged(text, tlen))) {
				free(text);
				return false;
			}
			free(text);
		}
		if (kill && ptr(tv) != NULL && tlen > 0) {
			killring_kill(tv);
		}
		if (!w.set_text(lo, hi, "", 0)) {
			return false;
		}
		if (ptr(tv) != NULL) {
			buffer_undo.record_edit(UndoDelete, w.cursor, ptr(tv), tlen);
		}
		return true;
	}
}

bool cmd_delete_word_forward(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (w == NULL || w.buffer == NULL || w.buffer.is_readonly) {
		return false;
	}
	if (n <= 0) {
		return false;
	}
	buffer_undo.begin_command(w.buffer, w.cursor);
	while (n-- > 0) {
		Location begin = w.cursor;
		w.move_forward_word(1);
		Location end = w.cursor;
		if (begin.line == end.line && begin.offset == end.offset) {
			break;
		}
		if (!delete_range_undo(w, begin, end, true)) {
			buffer_undo.end_command();
			return false;
		}
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_delete_word_backward(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (w == NULL || w.buffer == NULL || w.buffer.is_readonly) {
		return false;
	}
	if (n <= 0) {
		return false;
	}
	buffer_undo.begin_command(w.buffer, w.cursor);
	while (n-- > 0) {
		Location end = w.cursor;
		w.move_backward_word(1);
		Location begin = w.cursor;
		if (begin.line == end.line && begin.offset == end.offset) {
			break;
		}
		if (!delete_range_undo(w, begin, end, true)) {
			buffer_undo.end_command();
			return false;
		}
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_goto_bof(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL) {
		return true;
	}
	Location loc = { .line = 1, .offset = 0 };
	w.set_cursor(loc);
	return true;
}

bool cmd_goto_eof(bool f, int n) {
	Window *w = window_current();
	Location loc = {0};
	(void)f;
	(void)n;
	if (w == NULL || w.buffer == NULL) {
		return true;
	}
	loc.line = w.buffer.line_count_i();
	if (loc.line < 1) {
		loc.line = 1;
	}
	Line *line = w.buffer.line(loc.line);
	if (line != NULL) {
		loc.offset = line.byte_len();
	}
	w.set_cursor(loc);
	return true;
}

bool cmd_back_to_indentation(bool f, int n) {
	Window *w = window_current();
	Location loc = {0};
	(void)f;
	(void)n;
	if (w == NULL || w.buffer == NULL) {
		return true;
	}
	loc.line = w.cursor.line;
	Line *line = w.buffer.line(loc.line);
	if (line != NULL) {
		loc.offset = line.first_nonblank();
	}
	w.set_cursor(loc);
	return true;
}

bool cmd_mark_whole_buffer(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL || w.buffer == NULL) {
		return true;
	}
	Location mark = { .line = w.buffer.eof_line(), .offset = 0 };
	w.mark = mark;
	Location cur = { .line = 1, .offset = 0 };
	w.set_cursor(cur);
	w.should_redraw = true;
	display_set_echo("Mark set");
	return true;
}

bool cmd_refresh(bool f, int n) {
	(void)f;
	(void)n;
	display_invalidate();
	return true;
}

bool cmd_trim_whitespace(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL || w.buffer == NULL || w.buffer.is_readonly) {
		return false;
	}
	Line *line = w.buffer.line(w.cursor.line);
	if (line == NULL) {
		return false;
	}
	char[..] v = line.view();
	const char[..] vp = v;
	size_t pos = w.cursor.offset;
	size_t start = pos;
	while (start > 0) {
		char c = vp[start - 1];
		if (c != ' ' && c != '\t') {
			break;
		}
		start--;
	}
	size_t end = pos;
	while (end < len(v)) {
		char c = vp[end];
		if (c != ' ' && c != '\t') {
			break;
		}
		end++;
	}
	if (start == end) {
		return true;
	}
	Location begin = { .line = w.cursor.line, .offset = start };
	Location finish = { .line = w.cursor.line, .offset = end };
	buffer_undo.begin_command(w.buffer, w.cursor);
	if (!delete_range_undo(w, begin, finish, false)) {
		buffer_undo.end_command();
		return false;
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_transpose_chars(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL || w.buffer == NULL || w.buffer.is_readonly) {
		return false;
	}
	Line *line = w.buffer.line(w.cursor.line);
	if (line == NULL) {
		return false;
	}
	char[..] v = line.view();
	size_t offset = w.cursor.offset;
	size_t right_start = offset;
	size_t right_end = offset == len(v) ? offset : v.next_offset(right_start);
	if (offset == len(v)) {
		right_start = v.prev_offset(right_end);
	}
	if (right_start == right_end) {
		return false;
	}
	size_t left_end = right_start;
	size_t left_start = v.prev_offset(left_end);
	if (left_start == left_end) {
		return false;
	}
	size_t left_len = left_end - left_start;
	size_t right_len = right_end - right_start;
	Location begin = { .line = w.cursor.line, .offset = left_start };
	Location end = { .line = w.cursor.line, .offset = right_end };
	pool p {
		char[..] swapped = {0};
		if (!p.append(&swapped, v[right_start..right_end])) {
			return false;
		}
		if (!p.append(&swapped, v[left_start..left_end])) {
			return false;
		}
		buffer_undo.begin_command(w.buffer, w.cursor);
		char[..] oldv = {0};
		size_t olen = left_len + right_len;
		{
			char *old = region_text(w, begin, end, NULL);
			if (old != NULL) {
				if (!p.copy(&oldv, ranged(old, olen))) {
					free(old);
					buffer_undo.end_command();
					return false;
				}
				free(old);
			}
		}
		if (!w.set_text(begin, end, ptr(swapped), len(swapped))) {
			buffer_undo.end_command();
			return false;
		}
		if (ptr(oldv) != NULL) {
			buffer_undo.record_edit(UndoDelete, begin, ptr(oldv), olen);
		}
		buffer_undo.record_edit(UndoInsert, begin, ptr(swapped),
			len(swapped));
		buffer_undo.end_command();
		return true;
	}
}

static char ascii_tolower(char c) {
	if (c >= 'A' && c <= 'Z') {
		return (char)(c + ('a' - 'A'));
	}
	return c;
}

static char ascii_toupper(char c) {
	if (c >= 'a' && c <= 'z') {
		return (char)(c - ('a' - 'A'));
	}
	return c;
}

static bool transform_word_case(int mode) {
	/* mode: 0=lower, 1=upper, 2=capitalize */
	Window *w = window_current();
	size_t tlen = 0;
	size_t i = 0;
	bool first = true;
	if (w == NULL || w.buffer == NULL || w.buffer.is_readonly) {
		return false;
	}
	w.move_backward_word(1);
	Location start = w.cursor;
	w.move_forward_word(1);
	Location end = w.cursor;
	pool p {
		char *text = region_text(w, start, end, &tlen);
		char[..] tv = {0};
		char[..] oldv = {0};
		if (text == NULL || tlen == 0) {
			free(text);
			w.set_cursor(start);
			return false;
		}
		if (!p.copy(&tv, ranged(text, tlen))) {
			free(text);
			w.set_cursor(start);
			return false;
		}
		free(text);
		for (; i < len(tv); i++) {
			if (mode == 0) {
				tv[i] = ascii_tolower(tv[i]);
			} else if (mode == 1) {
				tv[i] = ascii_toupper(tv[i]);
			} else {
				if (first && ((tv[i] >= 'a' && tv[i] <= 'z') || (tv[i] >= 'A' && tv[i] <= 'Z'))) {
					tv[i] = ascii_toupper(tv[i]);
					first = false;
				} else if ((tv[i] >= 'a' && tv[i] <= 'z') || (tv[i] >= 'A' && tv[i] <= 'Z')) {
					tv[i] = ascii_tolower(tv[i]);
					first = false;
				}
			}
		}
		buffer_undo.begin_command(w.buffer, w.cursor);
		{
			char *old = region_text(w, start, end, NULL);
			if (old != NULL) {
				if (!p.copy(&oldv, ranged(old, tlen))) {
					free(old);
					buffer_undo.end_command();
					return false;
				}
				free(old);
			}
			if (!w.set_text(start, end, ptr(tv), len(tv))) {
				buffer_undo.end_command();
				return false;
			}
			if (ptr(oldv) != NULL) {
				buffer_undo.record_edit(UndoDelete, start, ptr(oldv), tlen);
			}
			buffer_undo.record_edit(UndoInsert, start, ptr(tv), len(tv));
		}
		buffer_undo.end_command();
		return true;
	}
}

bool cmd_lower_word(bool f, int n) {
	(void)f;
	(void)n;
	return transform_word_case(0);
}

bool cmd_upper_word(bool f, int n) {
	(void)f;
	(void)n;
	return transform_word_case(1);
}

bool cmd_cap_word(bool f, int n) {
	(void)f;
	(void)n;
	return transform_word_case(2);
}

static bool is_word_byte(char b) {
	return (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_';
}

static Location next_word_start(Buffer *buf, Location loc) {
	if (buf == NULL) {
		return loc;
	}
	int nlines = buf.line_count_i();
	size_t off = loc.offset;
	while (loc.line <= nlines) {
		Line *line = buf.line(loc.line);
		if (line == NULL) {
			return loc;
		}
		char[..] v = line.view();
		while (off < len(v) && !is_word_byte(v[off])) {
			off++;
		}
		if (off < len(v)) {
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

bool cmd_transpose_words(bool f, int n) {
	Window *w = window_current();
	size_t left_len = 0;
	size_t right_len = 0;
	(void)f;
	(void)n;
	if (w == NULL || w.buffer == NULL || w.buffer.is_readonly) {
		return false;
	}
	w.move_backward_word(1);
	Location left_start = w.cursor;
	w.move_forward_word(1);
	Location left_end = w.cursor;
	Location right_start = next_word_start(w.buffer, left_end);
	if (right_start.line == left_end.line && right_start.offset == left_end.offset) {
		return false;
	}
	w.set_cursor(right_start);
	w.move_forward_word(1);
	Location right_end = w.cursor;
	pool p {
		char[..] leftv = {0};
		char[..] rightv = {0};
		char *left_text = region_text(w, left_start, left_end, &left_len);
		char *right_text = region_text(w, right_start, right_end, &right_len);
		if (left_text == NULL || right_text == NULL) {
			free(left_text);
			free(right_text);
			return false;
		}
		if (!p.copy(&leftv, ranged(left_text, left_len)) ||
			!p.copy(&rightv, ranged(right_text, right_len))) {
			free(left_text);
			free(right_text);
			return false;
		}
		free(left_text);
		free(right_text);
		buffer_undo.begin_command(w.buffer, w.cursor);
		/* Replace right then left (jem.go CmdTransposeWords). */
		if (!w.set_text(right_start, right_end, ptr(leftv), left_len)) {
			buffer_undo.end_command();
			return false;
		}
		buffer_undo.record_edit(UndoDelete, right_start,
			ptr(rightv), right_len);
		buffer_undo.record_edit(UndoInsert, right_start,
			ptr(leftv), left_len);
		if (!w.set_text(left_start, left_end, ptr(rightv), right_len)) {
			buffer_undo.end_command();
			return false;
		}
		buffer_undo.record_edit(UndoDelete, left_start,
			ptr(leftv), left_len);
		buffer_undo.record_edit(UndoInsert, left_start,
			ptr(rightv), right_len);
		buffer_undo.end_command();
		return true;
	}
}

bool cmd_delete_backward(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (w == NULL) {
		return true;
	}
	if (n < 1) {
		n = 1;
	}
	buffer_undo.begin_command(w.buffer, w.cursor);
	while (n-- > 0) {
		Location end = w.cursor;
		Location begin = end;
		Line *line = w.buffer.line(end.line);
		if (end.offset > 0 && line != NULL) {
			begin.offset = line.view().prev_offset(end.offset);
		} else if (end.line > 1) {
			Line *prev = w.buffer.line(end.line - 1);
			begin.line = end.line - 1;
			begin.offset = prev != NULL ? prev.byte_len() : 0;
		} else {
			break;
		}
		if (!delete_range_undo(w, begin, end, false)) {
			break;
		}
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_delete_forward(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (w == NULL) {
		return true;
	}
	if (n < 1) {
		n = 1;
	}
	buffer_undo.begin_command(w.buffer, w.cursor);
	while (n-- > 0) {
		Location begin = w.cursor;
		Location end = begin;
		Line *line = w.buffer.line(begin.line);
		if (line != NULL && begin.offset < line.byte_len()) {
			end.offset = line.view().next_offset(begin.offset);
		} else if (begin.line < w.buffer.line_count_i()) {
			end.line = begin.line + 1;
			end.offset = 0;
		} else {
			break;
		}
		if (!delete_range_undo(w, begin, end, false)) {
			break;
		}
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_set_mark(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w != NULL) {
		w.mark = w.cursor;
		markring_push(w.cursor);
		w.should_redraw = true;
		display_set_echo("Mark set");
	}
	return true;
}

bool cmd_mark_push(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL) {
		return true;
	}
	markring_push(w.cursor);
	display_set_echo("[mark pushed]");
	return true;
}

bool cmd_mark_pop(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL) {
		return false;
	}
	auto (popped, pop_ok) = markring_pop();
	bool ok = pop_ok;
	Location loc = popped;
	if (!ok) {
		display_set_echo("[no saved mark]");
		return false;
	}
	w.set_cursor(loc);
	w.mark = loc;
	w.ensure_visible();
	w.should_redraw = true;
	w.should_update_mode_line = true;
	display_set_echo("[mark popped]");
	return true;
}

bool cmd_exchange_point_and_mark(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL || w.mark.line == 0) {
		display_set_echo("[no mark in this window]");
		return false;
	}
	Location t = w.cursor;
	w.set_cursor(w.mark);
	w.mark = t;
	w.ensure_visible();
	w.should_redraw = true;
	return true;
}

bool cmd_copy_register(bool f, int n) {
	Window *w = window_current();
	(void)f;
	(void)n;
	if (w == NULL || w.mark.line == 0) {
		display_set_echo("No mark set");
		return false;
	}
	push_listener(ListenerAskString);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskCopyRegister;
		}
	}
	minibuffer_begin("Register Name: ", 0);
	return true;
}

bool cmd_insert_register(bool f, int n) {
	(void)f;
	(void)n;
	push_listener(ListenerAskString);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskInsertRegister;
		}
	}
	minibuffer_begin("Register Name: ", 0);
	return true;
}

bool cmd_kill_region(bool f, int n) {
	Window *w = window_current();
	size_t tlen = 0;
	(void)f;
	(void)n;
	if (w == NULL || w.mark.line == 0) {
		display_set_echo("No mark set");
		return true;
	}
	Location begin = w.mark;
	Location end = w.cursor;
	pool p {
		char[..] tv = {0};
		char *text = region_text(w, begin, end, &tlen);
		if (text != NULL) {
			if (!p.copy(&tv, ranged(text, tlen))) {
				free(text);
				display_set_echo("Out of memory");
				return true;
			}
			free(text);
			killring_kill(tv);
		}
		buffer_undo.begin_command(w.buffer, w.cursor);
		{
			Location lo = begin;
			Location hi = end;
			if (begin.line > end.line || (begin.line == end.line && begin.offset > end.offset)) {
				lo = end;
				hi = begin;
			}
			w.set_text(lo, hi, "", 0);
		}
		if (ptr(tv) != NULL) {
			buffer_undo.record_edit(UndoDelete, w.cursor, ptr(tv), tlen);
		}
		buffer_undo.end_command();
		w.mark.line = 0;
		w.mark.offset = 0;
		w.should_redraw = true;
		return true;
	}
}

bool cmd_copy_region(bool f, int n) {
	Window *w = window_current();
	size_t tlen = 0;
	(void)f;
	(void)n;
	if (w == NULL || w.mark.line == 0) {
		display_set_echo("No mark set");
		return true;
	}
	pool p {
		char[..] tv = {0};
		char *text = region_text(w, w.mark, w.cursor, &tlen);
		if (text == NULL) {
			display_set_echo("Out of memory");
			return true;
		}
		if (!p.copy(&tv, ranged(text, tlen))) {
			free(text);
			display_set_echo("Out of memory");
			return true;
		}
		free(text);
		killring_kill(tv);
		w.mark.line = 0;
		w.mark.offset = 0;
		w.should_redraw = true;
		display_set_echo("Region copied");
		return true;
	}
}

bool cmd_kill_line(bool f, int n) {
	Window *w = window_current();
	size_t tlen = 0;
	(void)f;
	(void)n;
	if (w == NULL) {
		return true;
	}
	Location begin = w.cursor;
	Line *line = w.buffer.line(begin.line);
	Location end = begin;
	if (line != NULL && begin.offset < line.byte_len()) {
		end.offset = line.byte_len();
	} else if (begin.line < w.buffer.line_count_i()) {
		end.line = begin.line + 1;
		end.offset = 0;
	} else {
		return true;
	}
	pool p {
		char[..] tv = {0};
		char *text = region_text(w, begin, end, &tlen);
		if (text != NULL) {
			if (!p.copy(&tv, ranged(text, tlen))) {
				free(text);
				return true;
			}
			free(text);
			killring_kill(tv);
		}
		buffer_undo.begin_command(w.buffer, begin);
		w.set_text(begin, end, "", 0);
		if (ptr(tv) != NULL) {
			buffer_undo.record_edit(UndoDelete, begin, ptr(tv), tlen);
		}
		buffer_undo.end_command();
		return true;
	}
}

bool cmd_yank(bool f, int n) {
	Window *w = window_current();
	(void)f;
	if (n < 0) {
		return false;
	}
	/* After a kill, the ring is authoritative until clipboard is flushed.
	 * Otherwise try the system clipboard, but never discard ring text when
	 * the clipboard is empty/unavailable (Emacs keeps the kill-ring). */
	if (!killring_in_sequence() && !killring_clipboard_dirty()) {
		(void)killring_read_clipboard();
	}
	char[..] yank = killring_yank();
	if (w == NULL || len(yank) == 0) {
		display_set_echo("Nothing to yank");
		term_beep();
		return false;
	}
	buffer_undo.begin_command(w.buffer, w.cursor);
	while (n-- > 0) {
		Location at = w.cursor;
		if (!w.set_text(at, at, ptr(yank), len(yank))) {
			break;
		}
		buffer_undo.record_edit(UndoInsert, at, ptr(yank),
			len(yank));
	}
	buffer_undo.end_command();
	return true;
}

bool cmd_undo(bool f, int n) {
	Window *w = window_current();
	Buffer *undone = NULL;
	Location before = {0};
	(void)f;
	(void)n;
	if (buffer_undo.count == 0) {
		display_set_echo("No further undo");
		term_beep();
		return true;
	}
	if (!buffer_undo.undo_once(&before, &undone)) {
		display_set_echo("No further undo");
		term_beep();
		return true;
	}
	if (undone != NULL && buffer_current() != undone) {
		switch_to_buffer(undone);
		w = window_current();
	}
	if (w != NULL && w.buffer == undone) {
		w.set_cursor(before);
	}
	display_set_echo("Undo");
	return true;
}

bool runtime_finish_ask_filename(int phase, const char *text_copy) {
	Window *w = window_current();
	if (text_copy == NULL) {
		text_copy = "";
	}
	if (phase == (int)AskFindFile) {
		auto (buf, ok) = file_visit(ranged(text_copy, strlen(text_copy)));
		if (ok && buf != NULL) {
			window_switch_buffer(buf);
			tags_preload();
			display_set_echo("File visited");
		} else {
			display_set_echo("Visit failed");
		}
		return true;
	}
	if (phase == (int)AskWriteFile) {
		Buffer *b = buffer_current();
		const char[..] textv = ranged(text_copy, strlen(text_copy));
		if (len(textv) == 0 || b == NULL) {
			display_set_echo("Write failed");
			return true;
		}
		if (file_needs_overwrite_confirm(b, textv)) {
			push_listener(ListenerAskYesNo);
			{
				PromptListener *Ow = top_listener();
				if (Ow != NULL) {
					Ow.ask_phase = AskYesOverwrite;
					snprintf(Ow.ask_buf, sizeof(Ow.ask_buf), "%s", text_copy);
				}
			}
			minibuffer_begin("file changed on disk. overwrite (y/N) ", 1);
			return true;
		}
		if (file_save(b, textv)) {
			if (w != NULL) {
				w.should_redraw = true;
				w.should_update_mode_line = true;
			}
			display_set_echo("Wrote file");
		} else {
			display_set_echo("Write failed");
			term_beep();
		}
		return true;
	}
	if (phase == (int)AskReadFile) {
		if (*text_copy == 0) {
			display_set_echo("Read failed");
			return true;
		}
		if (file_read_into_current(ranged(text_copy, strlen(text_copy)))) {
			if (w != NULL) {
				w.buffer = buffer_current();
				w.cursor = w.buffer.cursor;
				w.top_line = 1;
				w.should_redraw = true;
				w.should_update_mode_line = true;
			}
		} else {
			display_set_echo("Read failed");
			term_beep();
		}
		return true;
	}
	return true;
}

bool cmd_write_file(bool f, int n) {
	Buffer *b = buffer_current();
	(void)f;
	(void)n;
	push_listener(ListenerAskFilename);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskWriteFile;
		}
	}
	if (b != NULL && len(b.file_name) > 0) {
		fuzzy_filename_open("Write file: ", b.file_name);
	} else {
		fuzzy_filename_open("Write file: ", str_empty());
	}
	return true;
}

bool cmd_save_buffer(bool f, int n) {
	Buffer *b = buffer_current();
	(void)f;
	(void)n;
	if (b == NULL) {
		return true;
	}
	if (len(b.file_name) == 0) {
		return cmd_write_file(false, 1);
	}
	if (file_needs_overwrite_confirm(b, "")) {
		push_listener(ListenerAskYesNo);
		{
			PromptListener *L = top_listener();
			if (L != NULL) {
				L.ask_phase = AskYesOverwrite;
				{
					int wn = snprintf(L.ask_buf, sizeof(L.ask_buf), "%s", b.file_name);
					(void)wn;
				}
			}
		}
		minibuffer_begin("file changed on disk. overwrite (y/N) ", 1);
		return true;
	}
	if (file_save(b, "")) {
		display_set_echo("Wrote file");
	} else {
		display_set_echo("Write failed");
		term_beep();
	}
	return true;
}

bool cmd_find_file(bool f, int n) {
	(void)f;
	(void)n;
	push_listener(ListenerAskFilename);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskFindFile;
		}
	}
	fuzzy_filename_open("Find file: ", str_empty());
	return true;
}

bool cmd_read_file(bool f, int n) {
	(void)f;
	(void)n;
	push_listener(ListenerAskFilename);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskReadFile;
		}
	}
	fuzzy_filename_open("Read file: ", str_empty());
	return true;
}

bool runtime_goto_line_number(int target) {
	Window *w = window_current();
	if (w == NULL || w.buffer == NULL) {
		return false;
	}
	Buffer *buf = w.buffer;
	if (target < 1 || target > buf.line_count_i()) {
		display_set_echo("Line number out of range");
		return false;
	}
	if (w.cursor.line != target || w.cursor.offset != 0) {
		markring_push(w.cursor);
	}
	Location loc = { .line = target, .offset = 0 };
	w.set_cursor(loc);
	return true;
}

static bool parse_positive_line(const char *s, int *out) {
	int n = 0;
	size_t i = 0;
	if (s == NULL || *s == 0 || out == NULL) {
		return false;
	}
	const char[..] sv = ranged(s, strlen(s));
	for (; i < len(sv); i++) {
		char c = sv[i];
		if (c < '0' || c > '9') {
			return false;
		}
		n = n * 10 + (c - '0');
		if (n == 0) {
			return false;
		}
	}
	*out = n;
	return true;
}

bool cmd_goto_line(bool f, int n) {
	if (f) {
		if (n <= 0) {
			display_set_echo("Line number out of range");
			return false;
		}
		return runtime_goto_line_number(n);
	}
	push_listener(ListenerAskString);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskGotoLine;
		}
	}
	minibuffer_begin("Goto line: ", 0);
	return true;
}

bool cmd_grep(bool f, int n) {
	(void)f;
	(void)n;
	push_listener(ListenerAskString);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskGrep;
		}
	}
	minibuffer_begin("grep: ", 0);
	return true;
}

bool cmd_compile(bool f, int n) {
	(void)f;
	(void)n;
	push_listener(ListenerAskString);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskCompile;
		}
	}
	minibuffer_begin("Compile: ", 0);
	{
		char *last = job_last_compile_command();
		if (last != NULL && *last != 0) {
			minibuffer_set_text(ranged(last, strlen(last)));
		}
	}
	return true;
}

bool cmd_goto_tag(bool f, int n) {
	char sym[256] = {0};
	(void)f;
	(void)n;
	if (tags_symbol_at_point(sym, sizeof(sym))) {
		bool ok = tags_goto_name(ranged(sym, strlen(sym)));
		if (ok && tags_picker_active()) {
			push_listener(ListenerTagPicker);
		}
		return ok;
	}
	push_listener(ListenerAskString);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskGotoTag;
		}
	}
	minibuffer_begin("Goto tag: ", 0);
	return true;
}

bool cmd_goto_buffer_tag(bool f, int n) {
	(void)f;
	(void)n;
	bool ok = tags_goto_buffer();
	if (ok && tags_picker_active()) {
		push_listener(ListenerTagPicker);
	}
	return ok;
}

bool cmd_build_tags(bool f, int n) {
	(void)f;
	(void)n;
	return tags_build();
}

bool cmd_describe_symbol(bool f, int n) {
	(void)f;
	(void)n;
	return tags_describe_symbol();
}

static bool insert_tag_completion(TagEntry *entry) {
	Window *w = window_current();
	char prefix[TagNameMax] = {0};
	if (w == NULL || w.buffer == NULL || entry == NULL ||
		entry.name.is_empty()) {
		return false;
	}
	if (w.buffer.is_readonly) {
		display_set_echo("[read-only buffer]");
		return false;
	}
	if (!tags_prefix_at_point(prefix, sizeof(prefix))) {
		display_set_echo("[completion: no prefix at point]");
		return false;
	}
	size_t plen = strlen(prefix);
	if (len(entry.name) < plen ||
		!entry.name[0 .. plen].eq(ranged(prefix, plen))) {
		return false;
	}
	size_t n = len(entry.name) - plen;
	if (n == 0) {
		return true;
	}
	Location at = w.cursor;
	const char[..] suffix = entry.name[plen ..];
	buffer_undo.begin_command(w.buffer, at);
	if (!w.set_text(at, at, ptr(suffix), n)) {
		buffer_undo.end_command();
		display_set_echo("[completion: insert failed]");
		return false;
	}
	buffer_undo.record_edit(UndoInsert, at, ptr(suffix), n);
	buffer_undo.end_command();
	display_set_echo("");
	return true;
}

bool cmd_complete_symbol(bool f, int n) {
	TagList matches = {0};
	char prefix[TagNameMax] = {0};
	(void)f;
	(void)n;
	if (!tags_prefix_at_point(prefix, sizeof(prefix))) {
		display_set_echo("[completion: no prefix at point]");
		return false;
	}
	if (!tags_ensure_loaded(false)) {
		return false;
	}
	if (!tags_collect_completions(ranged(prefix, strlen(prefix)), &matches)) {
		display_set_echo("[completion: cannot collect matches]");
		return false;
	}
	if (len(matches.items) == 0) {
		display_set_echo("[completion: no matches]");
		tags_list_free(&matches);
		return false;
	}
	if (len(matches.items) == 1) {
		bool ok = insert_tag_completion(matches.items[0]);
		tags_list_free(&matches);
		return ok;
	}
	if (!tags_picker_open(&matches, TagPickerComplete,
		"Complete: ", true)) {
		tags_list_free(&matches);
		return false;
	}
	push_listener(ListenerTagPicker);
	return true;
}

static void switch_to_buffer(Buffer *buf) {
	if (buf == NULL) {
		return;
	}
	window_switch_buffer(buf);
	tags_preload();
	display_set_echo("");
}

bool cmd_use_buffer(bool f, int n) {
	if (f && n > 0) {
		if (n <= (int)len(buffer_all) && buffer_all[n - 1] != NULL) {
			switch_to_buffer(buffer_all[n - 1]);
			return true;
		}
		display_set_echo("No such buffer");
		return false;
	}
	push_listener(ListenerUseBuffer);
	fuzzy_buffer_open();
	return true;
}

bool cmd_split_window(bool f, int n) {
	(void)f;
	(void)n;
	window_split();
	return true;
}

bool cmd_delete_other_windows(bool f, int n) {
	(void)f;
	(void)n;
	window_only();
	return true;
}

bool cmd_delete_window(bool f, int n) {
	(void)f;
	(void)n;
	window_delete();
	return true;
}

bool cmd_other_window(bool f, int n) {
	(void)f;
	(void)n;
	window_next();
	return true;
}

bool cmd_isearch_forward(bool f, int n) {
	char prompt[192] = {0};
	Window *w = window_current();
	(void)f;
	(void)n;
	search_begin(true, false);
	push_listener(ListenerIsearch);
	search_format_isearch_prompt(prompt, sizeof(prompt), "I-search",
		w != NULL ? w.buffer : NULL);
	display_set_echo(prompt);
	return true;
}

bool cmd_isearch_backward(bool f, int n) {
	char prompt[192] = {0};
	Window *w = window_current();
	(void)f;
	(void)n;
	search_begin(false, false);
	push_listener(ListenerIsearch);
	search_format_isearch_prompt(prompt, sizeof(prompt), "I-search backward",
		w != NULL ? w.buffer : NULL);
	display_set_echo(prompt);
	return true;
}

bool cmd_isearch_re_forward(bool f, int n) {
	char prompt[192] = {0};
	Window *w = window_current();
	(void)f;
	(void)n;
	search_begin(true, true);
	push_listener(ListenerIsearch);
	search_format_isearch_prompt(prompt, sizeof(prompt), "RE I-search",
		w != NULL ? w.buffer : NULL);
	display_set_echo(prompt);
	return true;
}

bool cmd_isearch_re_backward(bool f, int n) {
	char prompt[192] = {0};
	Window *w = window_current();
	(void)f;
	(void)n;
	search_begin(false, true);
	push_listener(ListenerIsearch);
	search_format_isearch_prompt(prompt, sizeof(prompt), "RE I-search backward",
		w != NULL ? w.buffer : NULL);
	display_set_echo(prompt);
	return true;
}

bool cmd_query_replace(bool f, int n) {
	char prompt[64] = {0};
	(void)f;
	(void)n;
	search_begin_replace();
	push_listener(ListenerReplace);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = 0;
		}
	}
	search_format_prompt(prompt, sizeof(prompt), "Replace");
	minibuffer_begin(ranged(prompt, strlen(prompt)), 0);
	return true;
}

bool cmd_query_re_replace(bool f, int n) {
	char prompt[64] = {0};
	(void)f;
	(void)n;
	search_begin_replace_re();
	push_listener(ListenerReplace);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = 0;
		}
	}
	search_format_prompt(prompt, sizeof(prompt), "Query re-replace");
	minibuffer_begin(ranged(prompt, strlen(prompt)), 0);
	return true;
}

bool cmd_toggle_theme(bool f, int n) {
	(void)f;
	(void)n;
	display_toggle_theme();
	display_set_echo("Theme toggled");
	return true;
}

bool cmd_start_macro(bool f, int n) {
	(void)f;
	(void)n;
	g_app.macro_recording = true;
	g_app.macro_len = 0;
	display_set_macro_state(true, false);
	display_set_echo("Defining keyboard macro...");
	return true;
}

bool cmd_end_macro(bool f, int n) {
	(void)f;
	(void)n;
	g_app.macro_recording = false;
	display_set_macro_state(false, g_app.macro_len > 0);
	display_set_echo("Keyboard macro defined");
	return true;
}

bool cmd_call_macro(bool f, int n) {
	int i = 0;
	(void)f;
	if (n < 1) {
		n = 1;
	}
	if (g_app.macro_len == 0) {
		return true;
	}
	g_app.macro_playing = true;
	while (n-- > 0) {
		for (; i < g_app.macro_len; i++) {
			event_enqueue(g_app.macro_tape[i]);
		}
	}
	g_app.macro_playing = false;
	return true;
}

bool cmd_universal_argument(bool f, int n) {
	(void)f;
	(void)n;
	push_listener(ListenerUniversal);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.universal_n = 4;
			L.universal_f = true;
		}
	}
	display_set_echo("C-u");
	return true;
}

bool cmd_quit(bool f, int n) {
	(void)n;
	if (!f && any_unsaved()) {
		push_listener(ListenerAskYesNo);
		{
			PromptListener *L = top_listener();
			if (L != NULL) {
				L.ask_phase = AskYesQuit;
			}
		}
		minibuffer_begin("Quit with unsaved buffers (Y/n)? ", 1);
		return true;
	}
	g_app.running = false;
	return true;
}

bool cmd_revert_file(bool f, int n) {
	Window *w = window_current();
	Buffer *buf = buffer_current();
	int line = 1;
	(void)f;
	(void)n;
	if (buf == NULL || len(buf.file_name) == 0) {
		display_set_echo("[no file associated with buffer]");
		return false;
	}
	if (w != NULL) {
		line = w.cursor.line;
	}
	if (buf.is_changed) {
		push_listener(ListenerAskYesNo);
		{
			PromptListener *L = top_listener();
			if (L != NULL) {
				L.ask_phase = AskYesRevert;
				snprintf(L.ask_buf, sizeof(L.ask_buf), "%d", line);
			}
		}
		minibuffer_begin("Buffer modified; revert anyway? (y/N) ", 1);
		return true;
	}
	if (!file_reload_current(line)) {
		display_set_echo("[revert failed]");
		return false;
	}
	display_set_echo("[Reverted]");
	return true;
}

static void append_key_text(char *out, size_t cap, const char *s) {
	if (out == NULL || s == NULL || cap == 0) {
		return;
	}
	size_t n = strlen(out);
	size_t sl = strlen(s);
	if (n + sl >= cap) {
		return;
	}
	memcpy(out + n, s, sl);
	{
		char[..] ov = ranged(out, cap);
		ov[n + sl] = 0;
	}
}

static void format_key_chord(uint32_t code, char *out, size_t cap) {
	char ch[2] = {0};
	if (out != NULL && cap > 0) {
		*out = 0;
	}
	if ((code & TermMETA) != 0) {
		append_key_text(out, cap, "M-");
	}
	if ((code & TermCTL) != 0) {
		append_key_text(out, cap, "C-");
	}
	if ((code & TermSHIFT) != 0) {
		append_key_text(out, cap, "S-");
	}
	uint32_t base = code & ~TermKeyMask;
	if (base == TermKeyTab) {
		append_key_text(out, cap, "TAB");
	} else if (base == TermKeyEnter) {
		append_key_text(out, cap, "ENTER");
	} else if (base == (uint32_t)' ') {
		append_key_text(out, cap, "SPC");
	} else if (base == 0x7F) {
		append_key_text(out, cap, "BACKSPACE");
	} else if (base == TermKeyUp) {
		append_key_text(out, cap, "UP");
	} else if (base == TermKeyDown) {
		append_key_text(out, cap, "DOWN");
	} else if (base == TermKeyLeft) {
		append_key_text(out, cap, "LEFT");
	} else if (base == TermKeyRight) {
		append_key_text(out, cap, "RIGHT");
	} else if (base == TermKeyHome) {
		append_key_text(out, cap, "HOME");
	} else if (base == TermKeyEnd) {
		append_key_text(out, cap, "END");
	} else if (base == TermKeyPageUp) {
		append_key_text(out, cap, "PGUP");
	} else if (base == TermKeyPageDown) {
		append_key_text(out, cap, "PGDOWN");
	} else if (base == TermKeyDelete) {
		append_key_text(out, cap, "DEL");
	} else if (base < 0x80) {
		ch[0] = (char)base;
		if (ch[0] >= 'A' && ch[0] <= 'Z') {
			ch[0] = (char)(ch[0] - 'A' + 'a');
		}
		append_key_text(out, cap, ch);
	}
}

static void format_key_label(uint32_t code, char *out, size_t cap) {
	if ((code & TermCTLX) != 0) {
		if (out != NULL && cap > 0) {
			*out = 0;
		}
		append_key_text(out, cap, "C-x ");
		format_key_chord(code & ~TermCTLX, out + strlen(out), cap - strlen(out));
		return;
	}
	format_key_chord(code, out, cap);
}

static bool key_is_mouse(uint32_t code) {
	uint32_t base = code & ~TermKeyMask;
	return base >= TermMouseLeft && base <= TermMouseDrag;
}

void command_bind_label(CommandFn fn, char *out, size_t cap) {
	int i = 0;
	if (out != NULL && cap > 0) {
		*out = 0;
	}
	if (fn == NULL) {
		return;
	}
	for (; i < g_bind_count; i++) {
		if (g_binds[i].fn != fn || key_is_mouse(g_binds[i].key)) {
			continue;
		}
		format_key_label(g_binds[i].key, out, cap);
		return;
	}
}

bool cmd_execute_extended(bool f, int n) {
	const char *names[MaxCommands] = {0};
	char binds_store[MaxCommands][32] = {0};
	const char *binds[MaxCommands] = {0};
	int i = 0;
	int ncmd = g_cmd_count;
	(void)f;
	(void)n;
	if (ncmd <= 0) {
		display_set_echo("No commands");
		return false;
	}
	if (ncmd > MaxCommands) {
		ncmd = MaxCommands;
	}
	for (; i < ncmd; i++) {
		names[i] = ptr(g_cmds[i].name);
		command_bind_label(g_cmds[i].fn, binds_store[i], sizeof(binds_store[i]));
		binds[i] = binds_store[i];
	}
	push_listener(ListenerMx);
	fuzzy_command_open(names, binds, ncmd, "→ ", NULL);
	return true;
}

void init_commands() {
	reg_cmd("forward-char", cmd_forward_char);
	reg_cmd("backward-char", cmd_backward_char);
	reg_cmd("next-line", cmd_next_line);
	reg_cmd("previous-line", cmd_prev_line);
	reg_cmd("forward-word", cmd_forward_word);
	reg_cmd("backward-word", cmd_backward_word);
	reg_cmd("forward-sexp", cmd_forward_sexp);
	reg_cmd("backward-sexp", cmd_backward_sexp);
	reg_cmd("scroll-up", cmd_forward_page);
	reg_cmd("scroll-down", cmd_backward_page);
	reg_cmd("beginning-of-line", cmd_beginning_of_line);
	reg_cmd("end-of-line", cmd_end_of_line);
	reg_cmd("beginning-of-buffer", cmd_goto_bof);
	reg_cmd("end-of-buffer", cmd_goto_eof);
	reg_cmd("back-to-indentation", cmd_back_to_indentation);
	reg_cmd("newline", cmd_newline);
	reg_cmd("newline-and-indent", cmd_newline_and_indent);
	reg_cmd("indent-line", cmd_indent_line);
	reg_cmd("close-brace", cmd_close_brace);
	reg_cmd("goto-match", cmd_goto_match);
	reg_cmd("beginning-of-defun", cmd_beginning_of_defun);
	reg_cmd("end-of-defun", cmd_end_of_defun);
	reg_cmd("mark-defun", cmd_mark_defun);
	reg_cmd("open-line", cmd_open_line);
	reg_cmd("delete-backward-char", cmd_delete_backward);
	reg_cmd("delete-char", cmd_delete_forward);
	reg_cmd("delete-word-forward", cmd_delete_word_forward);
	reg_cmd("delete-word-backward", cmd_delete_word_backward);
	reg_cmd("set-mark-command", cmd_set_mark);
	reg_cmd("push-mark", cmd_mark_push);
	reg_cmd("pop-mark", cmd_mark_pop);
	reg_cmd("exchange-point-and-mark", cmd_exchange_point_and_mark);
	reg_cmd("copy-to-register", cmd_copy_register);
	reg_cmd("insert-register", cmd_insert_register);
	reg_cmd("mark-whole-buffer", cmd_mark_whole_buffer);
	reg_cmd("kill-region", cmd_kill_region);
	reg_cmd("copy-region-as-kill", cmd_copy_region);
	reg_cmd("kill-line", cmd_kill_line);
	reg_cmd("yank", cmd_yank);
	reg_cmd("undo", cmd_undo);
	reg_cmd("transpose-chars", cmd_transpose_chars);
	reg_cmd("transpose-words", cmd_transpose_words);
	reg_cmd("downcase-word", cmd_lower_word);
	reg_cmd("upcase-word", cmd_upper_word);
	reg_cmd("capitalize-word", cmd_cap_word);
	reg_cmd("trim-whitespace", cmd_trim_whitespace);
	reg_cmd("comment-dwim", mode_comment_dwim);
	reg_cmd("fill-paragraph", mode_fill_paragraph);
	reg_cmd("quoted-insert", cmd_quote);
	reg_cmd("delete-blank-lines", cmd_delete_blank_lines);
	reg_cmd("transpose-lines", cmd_transpose_lines);
	reg_cmd("downcase-region", cmd_lower_region);
	reg_cmd("upcase-region", cmd_upper_region);
	reg_cmd("sort-region", cmd_sort_region);
	reg_cmd("camel-case", cmd_camel_case);
	reg_cmd("pascal-case", cmd_pascal_case);
	reg_cmd("snake-case", cmd_snake_case);
	reg_cmd("constant-case", cmd_constant_case);
	reg_cmd("mouse-left", cmd_mouse_left);
	reg_cmd("mouse-drag", cmd_mouse_drag);
	reg_cmd("mouse-wheel-up", cmd_mouse_wheel_up);
	reg_cmd("mouse-wheel-down", cmd_mouse_wheel_down);
	reg_cmd("recenter", cmd_refresh);
	reg_cmd("save-buffer", cmd_save_buffer);
	reg_cmd("find-file", cmd_find_file);
	reg_cmd("write-file", cmd_write_file);
	reg_cmd("read-file", cmd_read_file);
	reg_cmd("revert-buffer", cmd_revert_file);
	reg_cmd("goto-line", cmd_goto_line);
	reg_cmd("grep", cmd_grep);
	reg_cmd("compile", cmd_compile);
	reg_cmd("goto-tag", cmd_goto_tag);
	reg_cmd("goto-buffer-tag", cmd_goto_buffer_tag);
	reg_cmd("build-tags", cmd_build_tags);
	reg_cmd("complete-symbol", cmd_complete_symbol);
	reg_cmd("describe-symbol", cmd_describe_symbol);
	reg_cmd("switch-to-buffer", cmd_use_buffer);
	reg_cmd("kill-buffer", cmd_kill_buffer);
	reg_cmd("kill-buffer-fuzzy", cmd_kill_buffer_fuzzy);
	reg_cmd_doc("delete-this-file", cmd_delete_this_file,
		"Delete the current buffer's file and kill the buffer.");
	reg_cmd("insert-date", cmd_insert_date);
	reg_cmd("show-position", cmd_show_position);
	reg_cmd("set-eol-mode", cmd_set_eol_mode);
	reg_cmd_doc("set-variable", cmd_set_variable, "Set a named editor variable.");
	reg_cmd_doc("describe-variable", cmd_describe_variable, "Show one variable value and description.");
	reg_cmd_doc("describe-command", cmd_describe_command, "Show one command name and its description.");
	reg_cmd("split-window", cmd_split_window);
	reg_cmd("delete-other-windows", cmd_delete_other_windows);
	reg_cmd("delete-window", cmd_delete_window);
	reg_cmd("other-window", cmd_other_window);
	reg_cmd("isearch-forward", cmd_isearch_forward);
	reg_cmd("isearch-backward", cmd_isearch_backward);
	reg_cmd("isearch-re-forward", cmd_isearch_re_forward);
	reg_cmd("isearch-re-backward", cmd_isearch_re_backward);
	reg_cmd_doc("search-forward", cmd_search_forward, "Search forward for a string.");
	reg_cmd_doc("search-backward", cmd_search_backward, "Search backward for a string.");
	reg_cmd_doc("toggle-search-scope", cmd_toggle_search_scope,
		"Toggle search between one buffer and all buffers.");
	reg_cmd_doc("spawn", cmd_spawn, "Run a shell command.");
	reg_cmd_doc("spawn-cli", cmd_spawn_cli, "Open an interactive shell.");
	reg_cmd_doc("agent", cmd_agent, "Queue a suggestion for the default external agent CLI.");
	reg_cmd_doc("set-agent", cmd_set_agent, "Choose the default agent CLI detected on PATH.");
	reg_cmd("query-replace", cmd_query_replace);
	reg_cmd("query-re-replace", cmd_query_re_replace);
	reg_cmd("toggle-theme", cmd_toggle_theme);
	reg_cmd("start-kbd-macro", cmd_start_macro);
	reg_cmd("end-kbd-macro", cmd_end_macro);
	reg_cmd("call-last-kbd-macro", cmd_call_macro);
	reg_cmd("universal-argument", cmd_universal_argument);
	reg_cmd("save-buffers-kill-terminal", cmd_quit);
	reg_cmd("execute-extended-command", cmd_execute_extended);
	reg_cmd_doc("home", cmd_home, "Show bookmarks and recent files.");
	reg_cmd_doc("bookmark-toggle", cmd_bookmark_toggle,
		"Bookmark or unbookmark the current file.");

	bind_key(TermKeyRight, cmd_forward_char);
	bind_key(TermKeyLeft, cmd_backward_char);
	bind_key(TermKeyDown, cmd_next_line);
	bind_key(TermKeyUp, cmd_prev_line);
	bind_key(TermSHIFT | TermKeyRight, cmd_forward_word);
	bind_key(TermSHIFT | TermKeyLeft, cmd_backward_word);
	bind_key(TermSHIFT | TermKeyDown, cmd_forward_page);
	bind_key(TermSHIFT | TermKeyUp, cmd_backward_page);
	bind_key(TermMETA | (uint32_t)'F', cmd_forward_word);
	bind_key(TermMETA | (uint32_t)'B', cmd_backward_word);
	bind_key(TermCTL | TermMETA | (uint32_t)'F', cmd_forward_sexp);
	bind_key(TermCTL | TermMETA | (uint32_t)'B', cmd_backward_sexp);
	bind_key(TermCTL | (uint32_t)'\\', cmd_goto_match);
	bind_key(TermCTL | TermMETA | (uint32_t)'A', cmd_beginning_of_defun);
	bind_key(TermCTL | TermMETA | (uint32_t)'E', cmd_end_of_defun);
	bind_key(TermCTL | TermMETA | (uint32_t)'H', cmd_mark_defun);
	bind_key(TermKeyPageDown, cmd_forward_page);
	bind_key(TermKeyPageUp, cmd_backward_page);
	bind_key(TermCTL | (uint32_t)'V', cmd_forward_page);
	bind_key(TermMETA | (uint32_t)'V', cmd_backward_page);
	bind_key(TermCTL | (uint32_t)'F', cmd_forward_char);
	bind_key(TermCTL | (uint32_t)'B', cmd_backward_char);
	bind_key(TermCTL | (uint32_t)'N', cmd_next_line);
	bind_key(TermCTL | (uint32_t)'P', cmd_prev_line);
	bind_key(TermCTL | (uint32_t)'A', cmd_beginning_of_line);
	bind_key(TermCTL | (uint32_t)'E', cmd_end_of_line);
	bind_key(TermKeyHome, cmd_beginning_of_line);
	bind_key(TermKeyEnd, cmd_end_of_line);
	bind_key(TermMETA | (uint32_t)'<', cmd_goto_bof);
	bind_key(TermMETA | (uint32_t)'>', cmd_goto_eof);
	bind_key(TermMETA | (uint32_t)'M', cmd_back_to_indentation);
	bind_key(TermKeyEnter, cmd_newline_and_indent);
	bind_key((uint32_t)'\r', cmd_newline_and_indent);
	bind_key((uint32_t)'\n', cmd_newline_and_indent);
	bind_key(TermCTL | (uint32_t)'J', cmd_newline_and_indent);
	bind_key(TermKeyTab, cmd_indent_line);
	bind_key((uint32_t)'}', cmd_close_brace);
	bind_key(TermCTL | (uint32_t)'O', cmd_open_line);
	bind_key(TermCTL | (uint32_t)'H', cmd_delete_backward);
	bind_key(127, cmd_delete_backward);
	bind_key(TermKeyDelete, cmd_delete_forward);
	bind_key(TermCTL | (uint32_t)'D', cmd_delete_forward);
	bind_key(TermMETA | (uint32_t)'D', cmd_delete_word_forward);
	bind_key(TermMETA | (uint32_t)'H', cmd_delete_word_backward);
	bind_key(TermMETA | 0x7F, cmd_delete_word_backward);
	bind_key(TermCTL | (uint32_t)' ', cmd_set_mark);
	bind_key(TermCTL | (uint32_t)'W', cmd_kill_region);
	bind_key(TermMETA | (uint32_t)'W', cmd_copy_region);
	bind_key(TermCTL | (uint32_t)'K', cmd_kill_line);
	bind_key(TermCTL | (uint32_t)'Y', cmd_yank);
	bind_key(TermCTL | (uint32_t)'Z', cmd_undo);
	bind_key(TermCTL | (uint32_t)'T', cmd_transpose_chars);
	bind_key(TermMETA | (uint32_t)'T', cmd_transpose_words);
	bind_key(TermMETA | (uint32_t)'L', cmd_lower_word);
	bind_key(TermMETA | (uint32_t)'U', cmd_upper_word);
	bind_key(TermMETA | (uint32_t)'C', cmd_cap_word);
	bind_key(TermMETA | (uint32_t)'\\', cmd_trim_whitespace);
	bind_key(TermMETA | (uint32_t)';', mode_comment_dwim);
	bind_key(TermMETA | (uint32_t)'Q', mode_fill_paragraph);
	bind_key(TermCTL | (uint32_t)'Q', cmd_quote);
	bind_key(TermMouseLeft, cmd_mouse_left);
	bind_key(TermMouseDrag, cmd_mouse_drag);
	bind_key(TermMouseWheelUp, cmd_mouse_wheel_up);
	bind_key(TermMouseWheelDown, cmd_mouse_wheel_down);
	bind_key(TermCTLX | (uint32_t)'D', cmd_insert_date);
	bind_key(TermCTLX | (uint32_t)'=', cmd_show_position);
	bind_key(TermCTLX | (uint32_t)'!', cmd_spawn);
	bind_key(TermMETA | (uint32_t)'!', cmd_spawn_cli);
	bind_key(TermCTL | (uint32_t)'L', cmd_refresh);
	bind_key(TermCTL | (uint32_t)'S', cmd_isearch_forward);
	bind_key(TermCTL | (uint32_t)'R', cmd_isearch_backward);
	bind_key(TermMETA | TermCTL | (uint32_t)'S', cmd_isearch_re_forward);
	bind_key(TermMETA | TermCTL | (uint32_t)'R', cmd_isearch_re_backward);
	bind_key(TermCTL | (uint32_t)'U', cmd_universal_argument);
	bind_key(TermMETA | (uint32_t)'X', cmd_execute_extended);
	bind_key(TermMETA | (uint32_t)'%', cmd_query_replace);
	bind_key(TermMETA | (uint32_t)'G', cmd_goto_line);
	bind_key(TermMETA | (uint32_t)'.', cmd_goto_tag);
	bind_key(TermSHIFT | TermKeyTab, cmd_complete_symbol);
	bind_key(TermMETA | (uint32_t)'/', cmd_complete_symbol);
	bind_key(TermMETA | (uint32_t)'?', cmd_describe_symbol);
}

static bool execute(CommandFn fn, bool f, int n) {
	if (fn == NULL) {
		return true;
	}
	uint64_t echo_before = display_echo_generation();
	/* Ignore command success/failure for loop control (jem.go invokeCommand).
	 * Returning false from a command must not quit the editor — that made C-y
	 * with an empty clipboard look like a silent exit. */
	(void)fn(f, n);
	killring_tick();
	if (g_app.listener_top == 0 && !g_app.macro_recording &&
		!g_app.macro_playing && display_echo_generation() == echo_before) {
		tags_maybe_show_call_hint();
	}
	return g_app.running;
}

bool runtime_apply_yesno(int phase, bool yes, const char *ask_buf) {
	char linebuf[512] = {0};
	if (ask_buf != NULL) {
		snprintf(linebuf, sizeof(linebuf), "%s", ask_buf);
	}
	if (yes) {
		if (phase == (int)AskYesQuit) {
			g_app.running = false;
			return true;
		}
		if (phase == (int)AskYesRevert || phase == (int)AskYesDiskRevert) {
			int line = 1;
			(void)parse_positive_line(linebuf, &line);
			if (!file_reload_current(line)) {
				display_set_echo("[revert failed]");
			} else {
				display_set_echo("[Reverted]");
			}
			return true;
		}
		if (phase == (int)AskYesKillBuffer) {
			misc_kill_pending_yes();
			return true;
		}
		if (phase == (int)AskYesDeleteFile) {
			misc_delete_file_yes();
			return true;
		}
		if (phase == (int)AskYesOverwrite) {
			Buffer *b = buffer_current();
			const char[..] path = ranged(linebuf, strlen(linebuf));
			if (b != NULL && file_save(b, path)) {
				display_set_echo("Wrote file");
			} else {
				display_set_echo("Write failed");
				term_beep();
			}
			return true;
		}
		return true;
	}
	if (phase == (int)AskYesRevert) {
		display_set_echo("[not reverted]");
	} else if (phase == (int)AskYesDiskRevert) {
		display_set_echo("[keeping edited buffer]");
	} else if (phase == (int)AskYesOverwrite) {
		display_set_echo("[not overwritten]");
	} else if (phase == (int)AskYesKillBuffer) {
		misc_kill_pending_no();
	} else if (phase == (int)AskYesDeleteFile) {
		misc_delete_file_no();
	} else {
		display_set_echo("");
	}
	return true;
}

bool runtime_finish_ask_string(int phase, const char *text_in, const char *ask_in) {
	char text_copy[1024] = {0};
	char ask_copy[512] = {0};
	if (text_in != NULL) {
		snprintf(text_copy, sizeof(text_copy), "%s", text_in);
	}
	if (ask_in != NULL) {
		snprintf(ask_copy, sizeof(ask_copy), "%s", ask_in);
	}
	if (phase == (int)AskFindFile || phase == (int)AskWriteFile ||
		phase == (int)AskReadFile) {
		return runtime_finish_ask_filename(phase, text_copy);
	}
	if (phase == (int)AskGrep) {
		if (text_copy[0] == 0) {
			display_set_echo("Empty pattern");
			return true;
		}
		job_start_grep(text_copy);
		return true;
	}
	if (phase == (int)AskCompile) {
		if (text_copy[0] == 0) {
			display_set_echo("Empty command");
			return true;
		}
		job_start_compile(text_copy);
		return true;
	}
	if (phase == (int)AskGotoTag) {
		if (text_copy[0] == 0) {
			display_set_echo("Empty tag name");
			return true;
		}
		tags_goto_name(ranged(text_copy, strlen(text_copy)));
		if (tags_picker_active()) {
			push_listener(ListenerTagPicker);
		}
		return true;
	}
	if (phase == (int)AskGotoLine) {
		int line = 0;
		if (!parse_positive_line(text_copy, &line)) {
			display_set_echo("Invalid line number");
			return true;
		}
		runtime_goto_line_number(line);
		return true;
	}
	if (phase == (int)AskSetVariableValue) {
		(void)cmd_set_variable_value_from_text(ask_copy, text_copy);
		return true;
	}
	if (phase == (int)AskSearchForward) {
		return cmd_run_prompted_search(true, text_copy);
	}
	if (phase == (int)AskSearchBackward) {
		return cmd_run_prompted_search(false, text_copy);
	}
	if (phase == (int)AskSpawn) {
		return cmd_spawn_run_prompted(text_copy);
	}
	if (phase == (int)AskAgent) {
		return cmd_agent_enqueue(text_copy);
	}
	if (phase == (int)AskCopyRegister) {
		Window *rw = window_current();
		size_t tlen = 0;
		char msg[64] = {0};
		if (rw == NULL || rw.mark.line == 0) {
			display_set_echo("No mark set");
			return true;
		}
		{
			char name = text_copy[0];
			if (name == 0) {
				display_set_echo("[register name required]");
				return true;
			}
			pool p {
				char[..] tv = {0};
				char *text = region_text(rw, rw.mark, rw.cursor, &tlen);
				if (text == NULL && tlen > 0) {
					display_set_echo("[out of memory]");
					return true;
				}
				if (text != NULL) {
					if (!p.copy(&tv, ranged(text, tlen))) {
						free(text);
						display_set_echo("[out of memory]");
						return true;
					}
					free(text);
				}
				if (!register_set(name, tv)) {
					display_set_echo("[invalid register]");
					return true;
				}
				rw.mark.line = 0;
				rw.mark.offset = 0;
				rw.should_redraw = true;
				snprintf(msg, sizeof(msg), "Register '%c' copied.", name);
				display_set_echo(msg);
				return true;
			}
		}
	}
	if (phase == (int)AskInsertRegister) {
		Window *rw = window_current();
		char msg[64] = {0};
		char name = text_copy[0];
		if (name == 0) {
			display_set_echo("[register name required]");
			return true;
		}
		{
			char[..] data = register_get(name);
			if (len(data) == 0) {
				snprintf(msg, sizeof(msg), "[register '%c' not found]", name);
				display_set_echo(msg);
				return true;
			}
			if (rw == NULL) {
				return true;
			}
			{
				Location at = rw.cursor;
				buffer_undo.begin_command(rw.buffer, at);
				if (!rw.set_text(at, at, ptr(data), len(data))) {
					buffer_undo.end_command();
					display_set_echo("[insert failed]");
					return true;
				}
				buffer_undo.record_edit(UndoInsert, at, ptr(data), len(data));
				buffer_undo.end_command();
				snprintf(msg, sizeof(msg), "Register '%c' inserted.", name);
				display_set_echo(msg);
				return true;
			}
		}
	}
	return true;
}

static const char *runtime_prompt_kind(PromptListener *L) {
	if (L == NULL) {
		return "string";
	}
	if (L.kind == ListenerAskFilename) {
		return "filename";
	}
	if (L.kind == ListenerAskYesNo) {
		return "yesno";
	}
	if (L.kind == ListenerAskChoose) {
		return "choose";
	}
	if (L.kind == ListenerUseBuffer || L.kind == ListenerKillBuffer ||
		L.kind == ListenerDescribeCommand || L.kind == ListenerVarFuzzy ||
		L.kind == ListenerTagPicker || L.kind == ListenerMx) {
		return "fuzzy";
	}
	return "string";
}

static void runtime_prompt_message(PromptListener *L, char *dst, size_t cap) {
	if (dst == NULL || cap == 0) {
		return;
	}
	snprintf(dst, cap, "%s", "");
	if (L == NULL) {
		return;
	}
	if (L.kind == ListenerAskFilename) {
		if (L.ask_phase == (int)AskFindFile) {
			snprintf(dst, cap, "Find file: ");
		} else if (L.ask_phase == (int)AskWriteFile) {
			snprintf(dst, cap, "Write file: ");
		} else if (L.ask_phase == (int)AskReadFile) {
			snprintf(dst, cap, "Read file: ");
		} else {
			snprintf(dst, cap, "File: ");
		}
		return;
	}
	if (L.kind == ListenerAskYesNo) {
		snprintf(dst, cap, "Confirm (y/N)");
		return;
	}
	if (L.ask_phase == (int)AskGrep) {
		snprintf(dst, cap, "grep: ");
	} else if (L.ask_phase == (int)AskCompile) {
		snprintf(dst, cap, "compile: ");
	} else if (L.ask_phase == (int)AskGotoLine) {
		snprintf(dst, cap, "Goto line: ");
	} else if (L.ask_phase == (int)AskGotoTag) {
		snprintf(dst, cap, "Goto tag: ");
	} else if (L.ask_phase == (int)AskSpawn) {
		snprintf(dst, cap, "spawn: ");
	} else if (L.ask_phase == (int)AskAgent) {
		snprintf(dst, cap, "Agent prompt: ");
	} else if (L.ask_phase == (int)AskSearchForward) {
		snprintf(dst, cap, "search: ");
	} else if (L.ask_phase == (int)AskSearchBackward) {
		snprintf(dst, cap, "search backward: ");
	} else {
		snprintf(dst, cap, "Input: ");
	}
}

static void replace_echo_confirm() {
	char msg[512] = {0};
	const char *from = search_needle();
	SearchState *s = search_state();
	const char *to = "";
	Window *w = window_current();
	if (from == NULL) {
		from = "";
	}
	if (s != NULL) {
		to = s.replacement;
	}
	if (search_scope_is_all() && w != NULL && w.buffer != NULL && len(w.buffer.name) > 0) {
		snprintf(msg, sizeof(msg), "[%s] Replace '%s' with '%s'? (Y/n/!/+/esc)",
			w.buffer.name, from, to);
	} else {
		snprintf(msg, sizeof(msg), "Replace '%s' with '%s'? (Y/n/!/+/esc)", from, to);
	}
	display_set_echo(msg);
}

static void replace_finish(const char[..] msg) {
	pop_listener();
	search_end();
	display_set_echo(msg);
}

static bool replace_continue_or_finish() {
	SearchState *s = search_state();
	if (s != NULL && s.have_match) {
		replace_echo_confirm();
		return true;
	}
	replace_finish("Replaced");
	return true;
}

static void runtime_close_prompt_ui(PromptListener *L) {
	if (L == NULL) {
		return;
	}
	if (L.kind == ListenerAskFilename) {
		fuzzy_filename_close();
		return;
	}
	if (L.kind == ListenerUseBuffer || L.kind == ListenerKillBuffer) {
		fuzzy_buffer_close();
		return;
	}
	if (L.kind == ListenerDescribeCommand || L.kind == ListenerVarFuzzy ||
		L.kind == ListenerMx) {
		fuzzy_command_close();
		return;
	}
	if (L.kind == ListenerAskString || L.kind == ListenerAskYesNo ||
		L.kind == ListenerReplace) {
		if (minibuffer_active()) {
			minibuffer_cancel();
		}
	}
}

static bool handle_listener_key(uint32_t key) {
	PromptListener *L = top_listener();
	if (L == NULL) {
		return false;
	}
	killring_tick();
	if (L.kind == ListenerUniversal) {
		if (key >= '0' && key <= '9') {
			L.universal_n = (int)(key - (uint32_t)'0');
			display_set_echo("C-u digit");
			return true;
		}
		{
			bool f = L.universal_f;
			int n = L.universal_n;
			pop_listener();
			CommandFn fn = find_bind(key);
			if (fn != NULL) {
				return execute(fn, f, n);
			}
			if (key >= 32 && key < 0x110000 && (key & TermKeyMask) == 0 && key < 0x10000000) {
				g_pending_insert = key;
				return execute(cmd_insert_pending, f, n);
			}
			return true;
		}
	}
	if (L.kind == ListenerQuote) {
		int n = L.universal_n;
		pop_listener();
		if (n < 1) {
			n = 1;
		}
		return cmd_quote_handle_key(key, n);
	}
	if (L.kind == ListenerAskChoose) {
		return cmd_choose_handle_key(key);
	}
	if (L.kind == ListenerIsearch) {
		char isearch_label[32] = {0};
		char isearch_prefix[192] = {0};
		Window *isearch_win = window_current();
		Buffer *isearch_buf = isearch_win != NULL ? isearch_win.buffer : NULL;
		if (search_regexp()) {
			snprintf(isearch_label, sizeof(isearch_label), "RE I-search");
		} else {
			snprintf(isearch_label, sizeof(isearch_label), "I-search");
		}
		search_format_isearch_prompt(isearch_prefix, sizeof(isearch_prefix),
			isearch_label, isearch_buf);
		if (key == (TermCTL | (uint32_t)'G') || key == 27) {
			search_end();
			pop_listener();
			display_set_echo("");
			return true;
		}
		if (key == (TermCTL | (uint32_t)'S') ||
			key == (TermMETA | TermCTL | (uint32_t)'S')) {
			search_next();
			if (*search_last_error() != 0) {
				char err[80] = {0};
				snprintf(err, sizeof(err), "%s", search_last_error());
				display_set_echo(err);
			}
			return true;
		}
		if (key == (TermCTL | (uint32_t)'R') ||
			key == (TermMETA | TermCTL | (uint32_t)'R')) {
			g_search_force_backward();
			search_next();
			if (*search_last_error() != 0) {
				char err[80] = {0};
				snprintf(err, sizeof(err), "%s", search_last_error());
				display_set_echo(err);
			}
			return true;
		}
		if (key == (TermCTL | (uint32_t)'H') || key == 127) {
			search_backspace();
			search_update();
			if (*search_last_error() != 0) {
				char err[80] = {0};
				snprintf(err, sizeof(err), "%s", search_last_error());
				display_set_echo(err);
			} else {
				char msg[300] = {0};
				snprintf(msg, sizeof(msg), "%s%s", isearch_prefix, search_needle());
				display_set_echo(msg);
			}
			return true;
		}
		if (key == TermKeyEnter) {
			char *needle = search_needle();
			if (needle != NULL && *needle != 0) {
				minibuffer_history_add(needle);
			}
			search_end();
			pop_listener();
			display_set_echo("");
			return true;
		}
		if (key >= 32 && key < 127) {
			search_append_char(key);
			search_update();
			if (*search_last_error() != 0) {
				char err[80] = {0};
				snprintf(err, sizeof(err), "%s", search_last_error());
				display_set_echo(err);
			} else {
				char msg[300] = {0};
				snprintf(msg, sizeof(msg), "%s%s", isearch_prefix, search_needle());
				display_set_echo(msg);
			}
			return true;
		}
		return true;
	}
	if (L.kind == ListenerTagPicker) {
		FuzzyKeyResult fr = tags_picker_handle_key(key);
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			TagEntry *entry = tags_picker_selected();
			int purpose = tags_picker_purpose();
			tags_picker_close();
			pop_listener();
			if (entry == NULL) {
				display_set_echo("[no tag selected]");
				return true;
			}
			if (purpose == (int)TagPickerComplete) {
				insert_tag_completion(entry);
			} else {
				tags_visit_entry(entry);
			}
			return true;
		}
		tags_picker_close();
		pop_listener();
		display_set_echo("Quit");
		return true;
	}
	if (L.kind == ListenerUseBuffer) {
		FuzzyKeyResult fr = fuzzy_buffer_handle_key(key);
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			Buffer *buf = fuzzy_buffer_selected();
			fuzzy_buffer_close();
			pop_listener();
			if (buf == NULL) {
				display_set_echo("No such buffer");
				return true;
			}
			switch_to_buffer(buf);
			return true;
		}
		/* FuzzyAbort */
		fuzzy_buffer_close();
		pop_listener();
		display_set_echo("Quit");
		return true;
	}
	if (L.kind == ListenerKillBuffer) {
		FuzzyKeyResult fr = fuzzy_buffer_handle_key(key);
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			return cmd_kill_buffer_fuzzy_on_accept();
		}
		return cmd_kill_buffer_fuzzy_on_abort();
	}
	if (L.kind == ListenerMx) {
		FuzzyKeyResult fr = fuzzy_command_handle_key(key);
		char picked[64] = {0};
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			char *sel = fuzzy_command_selected();
			if (sel != NULL) {
				snprintf(picked, sizeof(picked), "%s", sel);
			}
			fuzzy_command_remember(picked);
			fuzzy_command_close();
			pop_listener();
			CommandFn fn = find_cmd(picked);
			if (fn == NULL) {
				display_set_echo("Unknown command");
				return true;
			}
			return execute(fn, false, 1);
		}
		fuzzy_command_close();
		pop_listener();
		display_set_echo("Quit");
		return true;
	}
	if (L.kind == ListenerAskFilename) {
		FuzzyKeyResult fr = fuzzy_filename_handle_key(key);
		int phase = L.ask_phase;
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			char text_copy[1024] = {0};
			char *raw = fuzzy_filename_text();
			if (raw != NULL) {
				snprintf(text_copy, sizeof(text_copy), "%s", raw);
			}
			fuzzy_filename_close();
			pop_listener();
			return runtime_finish_ask_filename(phase, text_copy);
		}
		fuzzy_filename_close();
		pop_listener();
		display_set_echo("Quit");
		return true;
	}
	if (L.kind == ListenerDescribeCommand) {
		FuzzyKeyResult fr = fuzzy_command_handle_key(key);
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			return cmd_describe_command_on_accept();
		}
		return cmd_describe_command_on_abort();
	}
	if (L.kind == ListenerVarFuzzy) {
		FuzzyKeyResult fr = fuzzy_command_handle_key(key);
		if (fr == FuzzyContinue) {
			return true;
		}
		if (fr == FuzzyAccept) {
			return cmd_var_fuzzy_on_accept();
		}
		return cmd_var_fuzzy_on_abort();
	}
	if (L.kind == ListenerAskString || L.kind == ListenerAskYesNo || L.kind == ListenerReplace) {
		if (key == 27 || key == (TermCTL | (uint32_t)'G')) {
			minibuffer_cancel();
			if (L.kind == ListenerReplace) {
				search_end();
			}
			pop_listener();
			display_set_echo("Quit");
			return true;
		}
		if ((L.kind == ListenerAskString ||
			(L.kind == ListenerReplace && L.ask_phase < 2)) &&
			(key == TermKeyUp ||
				key == (TermCTL | (uint32_t)'P'))) {
			if (!minibuffer_step_history(-1)) {
				term_beep();
			}
			return true;
		}
		if ((L.kind == ListenerAskString ||
			(L.kind == ListenerReplace && L.ask_phase < 2)) &&
			(key == TermKeyDown ||
				key == (TermCTL | (uint32_t)'N'))) {
			if (!minibuffer_step_history(1)) {
				term_beep();
			}
			return true;
		}
		if (L.kind == ListenerAskYesNo) {
			int phase = L.ask_phase;
			char linebuf[512] = {0};
			bool enter_yes = phase == (int)AskYesQuit ||
				phase == (int)AskYesKillBuffer;
			snprintf(linebuf, sizeof(linebuf), "%s", L.ask_buf);
			if (key == 'y' || key == 'Y' ||
				(key == TermKeyEnter && enter_yes)) {
				minibuffer_cancel();
				pop_listener();
				return runtime_apply_yesno(phase, true, linebuf);
			}
			if (key == 'n' || key == 'N' ||
				(key == TermKeyEnter && !enter_yes)) {
				minibuffer_cancel();
				pop_listener();
				return runtime_apply_yesno(phase, false, linebuf);
			}
			return true;
		}
		if (L.kind == ListenerReplace && L.ask_phase == 2) {
			if (key == 'y' || key == 'Y' || key == ' ' || key == TermKeyEnter) {
				search_replace_one();
				return replace_continue_or_finish();
			}
			if (key == 'n' || key == 'N' || key == 127 ||
				key == (TermCTL | (uint32_t)'H')) {
				search_next();
				return replace_continue_or_finish();
			}
			if (key == '!') {
				while (search_replace_one()) {
				}
				replace_finish("Replaced");
				return true;
			}
			if (key == '+') {
				search_replace_one();
				replace_finish("Replaced");
				return true;
			}
			if (key == 'q' || key == 'Q' || key == 27 ||
				key == (TermCTL | (uint32_t)'G')) {
				replace_finish("");
				return true;
			}
			{
				CommandFn fn = find_bind(key);
				if (fn != NULL) {
					pop_listener();
					search_end();
					display_set_echo("");
					return execute(fn, false, 1);
				}
			}
			term_beep();
			return true;
		}
		if (key == TermKeyEnter) {
			char text_copy[1024] = {0};
			char ask_copy[512] = {0};
			char with_prompt[320] = {0};
			char *raw = minibuffer_text();
			ListenerKind kind = L.kind;
			int phase = L.ask_phase;
			if (raw != NULL) {
				snprintf(text_copy, sizeof(text_copy), "%s", raw);
			}
			snprintf(ask_copy, sizeof(ask_copy), "%s", L.ask_buf);
			if (kind == ListenerAskString ||
				(kind == ListenerReplace && phase < 2)) {
				minibuffer_history_add(text_copy);
			}
			minibuffer_cancel();
			pop_listener();
			if (kind == ListenerAskString) {
				return runtime_finish_ask_string(phase, text_copy, ask_copy);
			}
			if (kind == ListenerReplace) {
				if (phase == 0) {
					search_set_needle(text_copy);
					if (text_copy[0] == 0) {
						search_end();
						return true;
					}
					push_listener(ListenerReplace);
					{
						PromptListener *N = top_listener();
						if (N != NULL) {
							N.ask_phase = 1;
						}
					}
					if (search_regexp()) {
						snprintf(with_prompt, sizeof(with_prompt),
							"Replace '%s' with (\\0..\\9): ", text_copy);
					} else {
						snprintf(with_prompt, sizeof(with_prompt),
							"Replace '%s' with: ", text_copy);
					}
					minibuffer_begin(ranged(with_prompt, strlen(with_prompt)), 0);
					return true;
				}
				if (phase == 1) {
					search_set_replacement(text_copy);
					search_update();
					{
						SearchState *s = search_state();
						if (s == NULL || !s.have_match) {
							search_end();
							display_set_echo("[not found]");
							return true;
						}
					}
					push_listener(ListenerReplace);
					{
						PromptListener *N = top_listener();
						if (N != NULL) {
							N.ask_phase = 2;
						}
					}
					replace_echo_confirm();
					return true;
				}
			}
			return true;
		}
		if (key == (TermCTL | (uint32_t)'H') || key == 127) {
			minibuffer_backspace();
			return true;
		}
		if (key >= 32 && (key & TermKeyMask) == 0 && key < 0x10000000) {
			minibuffer_insert(key);
			return true;
		}
		return true;
	}
	if (L.kind == ListenerCtlx) {
		uint32_t combined = TermCTLX | key;
		CommandFn fn = {0};
		bool f = L.universal_f;
		int n = L.universal_n;
		pop_listener();
		if (n < 1) {
			n = 1;
		}
		if (key == (TermCTL | (uint32_t)'C') || key == (uint32_t)'c') {
			return execute(cmd_quit, f, n);
		}
		if (key == (TermCTL | (uint32_t)'S') || key == (uint32_t)'s') {
			return execute(cmd_save_buffer, f, n);
		}
		if (key == (TermCTL | (uint32_t)'F') || key == (uint32_t)'f') {
			return execute(cmd_find_file, f, n);
		}
		if (key == (TermCTL | (uint32_t)'W') || key == (uint32_t)'w' || key == (uint32_t)'W') {
			return execute(cmd_write_file, f, n);
		}
		if (key == (TermCTL | (uint32_t)'R') || key == (uint32_t)'r') {
			return execute(cmd_read_file, f, n);
		}
		if (key == (TermCTL | (uint32_t)'V') || key == (uint32_t)'v') {
			return execute(cmd_revert_file, f, n);
		}
		if (key == (TermCTL | (uint32_t)'K') || key == (uint32_t)'k') {
			return execute(cmd_kill_buffer, f, n);
		}
		if (key == (uint32_t)'D' || key == (uint32_t)'d') {
			return execute(cmd_insert_date, f, n);
		}
		if (key == (uint32_t)'=') {
			return execute(cmd_show_position, f, n);
		}
		if (key == (uint32_t)'!') {
			return execute(cmd_spawn, f, n);
		}
		if (key == (uint32_t)'b' || key == (uint32_t)'B' || key == (TermCTL | (uint32_t)'B')) {
			return execute(cmd_use_buffer, f, n);
		}
		if (key == (uint32_t)'2') {
			return execute(cmd_split_window, f, n);
		}
		if (key == (uint32_t)'1') {
			return execute(cmd_delete_other_windows, f, n);
		}
		if (key == (uint32_t)'0') {
			return execute(cmd_delete_window, f, n);
		}
		if (key == (uint32_t)'o') {
			return execute(cmd_other_window, f, n);
		}
		if (key == (uint32_t)'(') {
			return execute(cmd_start_macro, f, n);
		}
		if (key == (uint32_t)')') {
			return execute(cmd_end_macro, f, n);
		}
		if (key == (uint32_t)'e') {
			return execute(cmd_call_macro, f, n);
		}
		if (key == (uint32_t)'h' || key == (uint32_t)'H') {
			return execute(cmd_mark_whole_buffer, f, n);
		}
		if (key == (uint32_t)'t' || key == (uint32_t)'T') {
			return execute(cmd_toggle_theme, f, n);
		}
		/* C-x C-o — delete blank lines */
		if (key == (TermCTL | (uint32_t)'O') || key == (TermCTL | (uint32_t)'o')) {
			return execute(cmd_delete_blank_lines, f, n);
		}
		/* C-x C-t — transpose lines */
		if (key == (TermCTL | (uint32_t)'T') || key == (TermCTL | (uint32_t)'t')) {
			return execute(cmd_transpose_lines, f, n);
		}
		/* C-x C-u — upcase region */
		if (key == (TermCTL | (uint32_t)'U') || key == (TermCTL | (uint32_t)'u')) {
			return execute(cmd_upper_region, f, n);
		}
		/* C-x C-l — downcase region */
		if (key == (TermCTL | (uint32_t)'L') || key == (TermCTL | (uint32_t)'l')) {
			return execute(cmd_lower_region, f, n);
		}
		/* C-x C-x — exchange point and mark */
		if (key == (TermCTL | (uint32_t)'X') || key == (TermCTL | (uint32_t)'x')) {
			return execute(cmd_exchange_point_and_mark, f, n);
		}
		/* C-x C-SPC — pop mark */
		if (key == (TermCTL | (uint32_t)' ')) {
			return execute(cmd_mark_pop, f, n);
		}
		/* C-x SPC — push mark */
		if (key == (uint32_t)' ') {
			return execute(cmd_mark_push, f, n);
		}
		/* C-x x — copy region to register */
		if (key == (uint32_t)'x' || key == (uint32_t)'X') {
			return execute(cmd_copy_register, f, n);
		}
		/* C-x g — insert register */
		if (key == (uint32_t)'g' || key == (uint32_t)'G') {
			return execute(cmd_insert_register, f, n);
		}
		(void)combined;
		(void)fn;
		display_set_echo("C-x unknown");
		return true;
	}
	return false;
}

/* stub used above — set search direction */
void g_search_force_backward() {
	SearchState *s = search_state();
	if (s != NULL) {
		s.forward = false;
	}
}

static bool handle_key(uint32_t key) {
	/* A live listener always consumes the key (jem.go). Do not fall through to
	 * self-insert after prompts/C-x — that corrupted quit-with-unsaved (y). */
	if (top_listener() != NULL) {
		(void)handle_listener_key(key);
		return g_app.running;
	}
	if (key == (TermCTL | (uint32_t)'X')) {
		push_listener(ListenerCtlx);
		display_set_echo("C-x-");
		return true;
	}
	if (key == (TermCTL | (uint32_t)'G')) {
		/* Agent jobs are async; C-g must not cancel them. */
		if (job_running() && !job_is_agent()) {
			job_cancel();
			return true;
		}
		if (job_is_agent()) {
			display_set_echo("[agent running]");
			return true;
		}
		display_set_echo("Quit");
		return true;
	}
	CommandFn fn = find_bind(key);
	if (fn != NULL) {
		return execute(fn, false, 1);
	}
	/* self-insert printable */
	if (key >= 32 && (key & TermKeyMask) == 0 && key < 0x10000000) {
		g_pending_insert = key;
		return execute(cmd_insert_pending, false, 1);
	}
	return true;
}

static bool handle_event(Event *e) {
	if (e == NULL) {
		return true;
	}
	switch (e.kind) {
	case EventKey:
		if (g_app.macro_recording && !g_app.macro_playing && g_app.macro_len < 256) {
			g_app.macro_tape[g_app.macro_len++] = *e;
		}
		return handle_key(e.key_code);
	case EventResize:
		term_refresh_size();
		window_retile();
		return true;
	case EventQuit:
		return execute(cmd_quit, e.quit_force, 1);
	case EventPaste:
		if (e.paste_data != NULL && e.paste_len > 0) {
			if (minibuffer_active()) {
				(void)minibuffer_insert_paste(
					ranged(e.paste_data, e.paste_len, e.paste_len));
			} else {
				Window *w = window_current();
				if (w != NULL && w.buffer != NULL) {
					Location at = w.cursor;
					buffer_undo.begin_command(w.buffer, at);
					if (w.set_text(at, at, e.paste_data, e.paste_len)) {
						buffer_undo.record_edit(UndoInsert, at,
							e.paste_data, e.paste_len);
					}
					buffer_undo.end_command();
				}
			}
		}
		killring_tick();
		return true;
	case EventMouse:
		return true;
	case EventCommand: {
		CommandFn fn = find_cmd(e.command_name);
		int top = g_app.listener_top;
		if (fn == NULL) {
			if (e.rpc_id != 0) {
				rpc_complete(e.rpc_id, false, "unknown command");
			}
			return true;
		}
		if (e.rpc_id != 0) {
			pool rpc_args {
				auto (args, aok) = rpc_pending_args(&rpc_args, e.rpc_id);
				if (aok && args != NULL) {
					const char* aerr = NULL;
					(void)runtime_rpc_try_args(e.command_name, args, &aerr);
					if (aerr != NULL) {
						rpc_complete(e.rpc_id, false, aerr);
					} else {
						rpc_complete(e.rpc_id, true, NULL);
					}
					return true;
				}
			}
		}
		bool ok = execute(fn, e.command_f, e.command_n < 1 ? 1 : e.command_n);
		if (e.rpc_id != 0) {
			if (g_app.listener_top > top) {
				if (rpc_pending_interactive(e.rpc_id)) {
					PromptListener *L = top_listener();
					char msg[128] = {0};
					runtime_prompt_message(L, msg, sizeof(msg));
					uint64_t prompt_id = rpc_offer_prompt(e.rpc_id, runtime_prompt_kind(L), msg);
					if (prompt_id != 0 && L != NULL) {
						L.rpc_prompt_id = prompt_id;
					} else if (prompt_id == 0) {
						while (g_app.listener_top > top) {
							runtime_close_prompt_ui(top_listener());
							pop_listener();
						}
					}
				} else {
					while (g_app.listener_top > top) {
						runtime_close_prompt_ui(top_listener());
						pop_listener();
					}
					rpc_complete(e.rpc_id, false, "needs_prompt");
				}
			} else if (!ok) {
				rpc_complete(e.rpc_id, false, "command failed");
			} else {
				rpc_complete(e.rpc_id, true, NULL);
			}
		}
		return true;
	}
	case EventPromptReply: {
		PromptListener *L = top_listener();
		int below = g_app.listener_top - 1;
		uint64_t old_prompt = e.prompt_id;
		if (L == NULL || L.rpc_prompt_id != e.prompt_id) {
			rpc_prompt_close(e.prompt_id);
			if (e.reply_rpc_id != 0) {
				rpc_complete(e.reply_rpc_id, false, "unknown prompt");
			}
			return true;
		}
		if (e.prompt_cancelled) {
			runtime_close_prompt_ui(L);
			pop_listener();
			rpc_prompt_close(old_prompt);
			if (e.reply_rpc_id != 0) {
				rpc_complete(e.reply_rpc_id, false, "cancelled");
			}
			return true;
		}
		if (L.kind == ListenerAskYesNo) {
			int phase = L.ask_phase;
			char ask_copy[512] = {0};
			bool yes = false;
			if (e.prompt_has_yes) {
				yes = e.prompt_yes;
			}
			if (!e.prompt_has_yes) {
				if (e.reply_rpc_id != 0) {
					rpc_complete(e.reply_rpc_id, false, "missing_arg:yes");
				}
				return true;
			}
			snprintf(ask_copy, sizeof(ask_copy), "%s", L.ask_buf);
			runtime_close_prompt_ui(L);
			pop_listener();
			rpc_prompt_close(old_prompt);
			(void)runtime_apply_yesno(phase, yes, ask_copy);
		} else if (L.kind == ListenerAskFilename) {
			int phase = L.ask_phase;
			runtime_close_prompt_ui(L);
			pop_listener();
			rpc_prompt_close(old_prompt);
			(void)runtime_finish_ask_filename(phase, e.prompt_value);
		} else if (L.kind == ListenerAskString) {
			int phase = L.ask_phase;
			char ask_copy[512] = {0};
			snprintf(ask_copy, sizeof(ask_copy), "%s", L.ask_buf);
			runtime_close_prompt_ui(L);
			pop_listener();
			rpc_prompt_close(old_prompt);
			(void)runtime_finish_ask_string(phase, e.prompt_value, ask_copy);
		} else {
			runtime_close_prompt_ui(L);
			pop_listener();
			rpc_prompt_close(old_prompt);
			if (e.reply_rpc_id != 0) {
				rpc_complete(e.reply_rpc_id, false, "prompt kind not supported");
			}
			return true;
		}
		if (g_app.listener_top > below) {
			/* Nested confirm/prompt opened by finish helper. */
			PromptListener *N = top_listener();
			char msg[128] = {0};
			runtime_prompt_message(N, msg, sizeof(msg));
			if (e.reply_rpc_id != 0) {
				uint64_t prompt_id = rpc_offer_prompt(e.reply_rpc_id, runtime_prompt_kind(N), msg);
				if (prompt_id != 0) {
					N.rpc_prompt_id = prompt_id;
				} else {
					runtime_close_prompt_ui(N);
					pop_listener();
				}
			} else {
				runtime_close_prompt_ui(N);
				pop_listener();
			}
			return true;
		}
		if (e.reply_rpc_id != 0) {
			rpc_complete(e.reply_rpc_id, true, NULL);
		}
		return true;
	}
	default:
		return true;
	}
}

/* Drain rpc I/O and pending events (tests / non-TTY helpers). */
void runtime_rpc_pump() {
	Event e = {EventNone};
	rpc_poll();
	while (event_try_dequeue(&e)) {
		(void)handle_event(&e);
		event_free(&e);
	}
}

// runtime_run is the process entry after main.
// file_check_reload reloads the current buffer when its file changes on disk
// (jem.go CheckReloadCurrentBuffer / jem.c file_check_reload).
static void file_check_reload() {
	int line = 1;

	if (minibuffer_active() || g_app.dispatching || g_app.listener_top > 0) {
		return;
	}
	if (!file_check_reload_current(false, g_app.auto_revert_mode, true, &line)) {
		return;
	}
	push_listener(ListenerAskYesNo);
	{
		PromptListener *L = top_listener();
		if (L != NULL) {
			L.ask_phase = AskYesDiskRevert;
			snprintf(L.ask_buf, sizeof(L.ask_buf), "%d", line);
		}
	}
	minibuffer_begin("File changed on disk; revert (y/N) ", 1);
}

void runtime_after_buffer_edit(Buffer *buf, Location begin, Location end, Location new_end) {
	window_remap_after_edit(buf, begin, end, new_end);
	search_after_buffer_edit(buf, begin, end, new_end);
	mouse_after_buffer_edit(buf);
}

static void runtime_after_file_visit(Buffer *buf) {
	if (buf == NULL || len(buf.file_name) == 0) {
		return;
	}
	if (len(buf.name) > 0 && buf.name[0] == '*') {
		return;
	}
	state_recent_push(buf.file_name);
}

/* Bracketed paste often carries CRLF/CR; buffer lines only split on \n, so a
 * literal CR ends up in the cell grid and the TTY treats it as carriage-return
 * (cursor to col 0 → gutter overrun). Also drop NULs and other C0 controls. */
static size_t paste_sanitize(char[..] data) {
	size_t i = 0;
	size_t j = 0;
	size_t n = len(data);
	for (; i < n; i++) {
		char ch = data[i];
		if (ch == '\r') {
			data[j++] = '\n';
			if (i + 1 < n && data[i + 1] == '\n') {
				i++;
			}
			continue;
		}
		if (ch == '\0' || ch == 0x7F) {
			continue;
		}
		if (ch < 32 && ch != '\t' && ch != '\n') {
			continue;
		}
		data[j++] = ch;
	}
	return j;
}

static void term_event_on_paste(char[..] data) {
	char *raw = ptr(data);
	size_t n = paste_sanitize(data);
	if (raw == NULL || n == 0) {
		free(raw);
		return;
	}
	event_enqueue(event_paste(raw, n));
}

static void term_event_on_resize() {
	event_enqueue(event_resize());
}

void runtime_run(const char[..][..] args) {
	bool want_rpc = true;
	char rpc_bind[128] = "127.0.0.1:0";
	char rpc_instance[64] = "default";
	char rpc_token[64] = {0};

	memset(&g_app, 0, sizeof(g_app));
	g_app.running = true;
	vars_init();

	buffer_list_init();
	buffer_set_after_edit(runtime_after_buffer_edit);
	window_init();
	init_commands();
	job_init();

	{
		auto (ok, val) = os_env("JEM_RPC");
		if (ok) {
			if (len(val) == 0 || val.eq("off") || val.eq("0")) {
				want_rpc = false;
			} else {
				cstr_write(rpc_bind, val);
			}
		}
	}
	{
		auto (ok, val) = os_env("JEM_SOCKET");
		if (ok && len(val) > 0) {
			cstr_write(rpc_bind, val);
			want_rpc = true;
		}
	}
	{
		auto (ok, val) = os_env("JEM_INSTANCE");
		if (ok && len(val) > 0) {
			cstr_write(rpc_instance, val);
		}
	}
	{
		auto (ok, val) = os_env("JEM_TOKEN");
		if (ok && len(val) > 0) {
			cstr_write(rpc_token, val);
		}
	}

	{
		TermConfig cfg = { 0 };
		cstr_write(cfg.prog, "jem");
		cfg.require_kitty = true;
		cfg.mouse = true;
		cfg.allow_non_tty = true;
		cfg.reserve_bottom = 1;
		cfg.on_paste = term_event_on_paste;
		cfg.on_resize = term_event_on_resize;
		if (!term_open(cfg)) {
			os_exit(1);
		}
	}
	/* Restore cooked/main screen before panic/bounds lines hit stderr. */
	crash_init(term_close);
	display_init();
	config_load();
	state_load();
	display_set_bookmarked_fn(state_path_bookmarked);
	file_set_after_visit(runtime_after_file_visit);

	/* Load argv files; leave *scratch* alone; show the first path (jem.go).
	 * args[0] is the program name; remaining entries are views into argv (NUL excluded). */
	{
		Buffer *first = NULL;
		size_t i = 1;
		for (; i < len(args); i++) {
			const char[..] arg = args[i];
			if (len(arg) == 0) {
				continue;
			}
			if (arg.eq("--no-rpc")) {
				want_rpc = false;
				continue;
			}
			if (arg.starts_with("--rpc=")) {
				cstr_write(rpc_bind, arg[6..]);
				want_rpc = true;
				continue;
			}
			if (arg.eq("--rpc") || arg.eq("--socket")) {
				if (i + 1 < len(args)) {
					i++;
					cstr_write(rpc_bind, args[i]);
					want_rpc = true;
				}
				continue;
			}
			if (arg.starts_with("--instance=")) {
				cstr_write(rpc_instance, arg[11..]);
				continue;
			}
			if (arg.eq("--instance")) {
				if (i + 1 < len(args)) {
					i++;
					cstr_write(rpc_instance, args[i]);
				}
				continue;
			}
			auto (buf, ok) = file_visit(arg);
			if (!ok || buf == NULL) {
				continue;
			}
			if (first == NULL) {
				first = buf;
			}
		}
		if (first != NULL && window_current() != NULL) {
			window_switch_buffer(first);
			tags_preload();
		} else {
			(void)cmd_home(false, 1);
		}
	}
	if (want_rpc) {
		if (rpc_init(ranged(rpc_bind, strlen(rpc_bind)),
			ranged(rpc_instance, strlen(rpc_instance)),
			ranged(rpc_token, strlen(rpc_token)))) {
			runtime_rpc_install_hooks();
		}
	}
	window_retile();
	g_escape_pending = false;

	while (g_app.running) {
		job_poll();
		agent_kick();
		rpc_poll();
		if (job_take_tags_changed()) {
			tags_invalidate();
			tags_preload();
		}
		file_check_reload();

		/* Handle work that arrived since last paint (including input harvested
		 * during the previous screen_sync). */
		{
			Event e = {EventNone};
			while (event_try_dequeue(&e)) {
				if (!handle_event(&e)) {
					g_app.running = false;
				}
				event_free(&e);
			}
		}
		if (!g_app.running) {
			break;
		}

		display_update();

		if (!term_is_tty()) {
			os_sleep_ms(100);
			continue;
		}

		/* Decode any keys that arrived while we painted. */
		{
			auto (key, ok) = term_try_read_key(0);
			while (ok) {
				uint32_t editor_key = 0;
				if (key != TermKeyPasteComplete &&
					prepare_editor_key(key, &editor_key)) {
					if (editor_key == TermMouseDrag) {
						event_enqueue_key_coalesced(editor_key);
					} else {
						event_enqueue(event_key(editor_key));
					}
				}
				auto (next, more) = term_try_read_key(0);
				key = next;
				ok = more;
			}
		}
		if (event_queue_len() > 0) {
			/* Stay responsive under burst typing/drags: skip the idle poll. */
			continue;
		}

		{
			auto (key, ok) = term_try_read_key(100);
			while (ok) {
				uint32_t editor_key = 0;
				if (key != TermKeyPasteComplete &&
					prepare_editor_key(key, &editor_key)) {
					if (editor_key == TermMouseDrag) {
						event_enqueue_key_coalesced(editor_key);
					} else {
						event_enqueue(event_key(editor_key));
					}
				}
				auto (next, more) = term_try_read_key(0);
				key = next;
				ok = more;
			}
		}
	}
	rpc_shutdown();
	term_close();
	display_shutdown();
	/* Normal return: modc uniquified colliding local slots so CRT fini no longer
	 * SIGSEGV after minibuffer use. Prefer this over _exit/os_exit. */
}
