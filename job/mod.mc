// job — background compile/grep via os.Cmd + Poll (non-blocking main loop).
#include "buffer"
#include "display"
#include "window"
#include "markring"
#include "file"
#include "fs"
#include "os"
#include "path"
#include "str"
#include "syntax"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>

enum {
	JobOutCap = 1024 * 1024,
	JobErrCap = 16 * 1024,
	JobPathMax = 4096,
	JobMaxArgs = 32
};

enum JobKind {
	JobNone = 0,
	JobGrep = 1,
	JobCompile = 2,
	JobTags = 3,
	JobAgent = 4
};

/* Contiguous blob: JobLocHead then NUL-terminated path (freed via free()). */
struct JobLocHead {
	int line;
	int column;
};

static int g_job_kind = JobNone;
static Cmd g_job_cmd = {
	0 };
static File g_job_out = {
	0 };
static bool g_job_out_open;
static File g_job_err = {
	0 };
static bool g_job_err_open;
static char[..] g_job_buf = {
	0 };
static char[..] g_job_err_buf = {
	0 };
static char g_job_root[JobPathMax] = {
	0 };
static char g_job_arg0[1024] = {
	0 };
static char g_last_compile[256] = {
	0 };
static char g_job_tags_target[JobPathMax] = {
	0 };
static char g_job_tags_temp[JobPathMax] = {
	0 };
static bool g_job_tags_changed;
static void (*g_agent_done)(int exit_code, char *raw, size_t n, bool truncated, char *cmd);

static void job_bufs_reset() {
	str_free(&g_job_buf);
	g_job_buf = str_empty();
	str_free(&g_job_err_buf);
	g_job_err_buf = str_empty();
}

/* Ensure a trailing NUL past len for C %s / char* call sites. */
static bool job_buf_nul(char[..]* s) {
	if (s == NULL) {
		return false;
	}
	if (!str_reserve(s, len(*s) + 1)) {
		return false;
	}
	{
		char[..] z = ranged(ptr(*s), len(*s) + 1, cap(*s));
		z[len(*s)] = 0;
	}
	return true;
}

static bool job_accum_append(const char[..] src) {
	size_t n = len(src);
	size_t cur = len(g_job_buf);
	if (n == 0 || ptr(src) == NULL) {
		return true;
	}
	if (cur >= (size_t)JobOutCap) {
		return true;
	}
	if (cur + n > (size_t)JobOutCap) {
		n = (size_t)JobOutCap - cur;
	}
	if (!str_append(&g_job_buf, ranged(ptr(src), n))) {
		return false;
	}
	return job_buf_nul(&g_job_buf);
}

static bool job_err_append(const char[..] src) {
	size_t n = len(src);
	size_t cur = len(g_job_err_buf);
	if (n == 0 || ptr(src) == NULL) {
		return true;
	}
	if (cur >= (size_t)JobErrCap) {
		return true;
	}
	if (cur + n > (size_t)JobErrCap) {
		n = (size_t)JobErrCap - cur;
	}
	if (!str_append(&g_job_err_buf, ranged(ptr(src), n))) {
		return false;
	}
	return job_buf_nul(&g_job_err_buf);
}

static void job_clear() {
	if (g_job_out_open) {
		g_job_out.close();
		g_job_out_open = false;
	}
	if (g_job_err_open) {
		g_job_err.close();
		g_job_err_open = false;
	}
	g_job_cmd.close();
	g_job_kind = JobNone;
}

static bool job_project_root(char *dst, size_t cap) {
	Buffer *cur = buffer_current();

	if (cur != NULL && len(cur.file_name) > 0) {
		char[..] logical = cur.file_name;
		{
			char[..] d = logical.dir();
			if (len(d) > 0 && ptr(d) != NULL) {
				int n = snprintf(dst, cap, "%s", d);
				if (n >= 0 && (size_t)n < cap) {
					return true;
				}
			}
		}
	}
	pool p {
		auto (cw, ok) = os_cwd(&p);
		if (!ok || len(cw) == 0) {
			return false;
		}
		int n = snprintf(dst, cap, "%.*s", (int)len(cw), ptr(cw));
		if (n < 0 || (size_t)n >= cap) {
			return false;
		}
		return true;
	}
}

[[provides]] void *job_loc_alloc(char *path, int line, int column) {
	if (path == NULL) {
		return NULL;
	}
	size_t plen = strlen(path);
	JobLocHead *h = malloc(sizeof(JobLocHead) + plen + 1);
	if (h == NULL) {
		return NULL;
	}
	h.line = line;
	h.column = column;
	memcpy((char *)(h + 1), path, plen + 1);
	return h;
}

static char *job_loc_path(JobLocHead *h) {
	if (h == NULL) {
		return NULL;
	}
	return (char *)(h + 1);
}

static bool job_path_is_abs(char *p) {
	if (p == NULL || *p == 0) {
		return false;
	}
	if (*p == '/') {
		return true;
	}
	return false;
}

static bool job_abs_path(char *dst, size_t cap, char *rel) {
	if (rel == NULL || dst == NULL || cap < 2) {
		return false;
	}
	if (job_path_is_abs(rel)) {
		if (strlen(rel) >= cap) {
			return false;
		}
		snprintf(dst, cap, "%s", rel);
		return true;
	}
	pool p {
		auto (jv, jok) = path_join(&p,
			ranged(g_job_root, strlen(g_job_root)), ranged(rel, strlen(rel)));
		if (!jok || len(jv) == 0) {
			return false;
		}
		int n = snprintf(dst, cap, "%.*s", (int)len(jv), ptr(jv));
		if (n < 0 || (size_t)n >= cap) {
			return false;
		}
		return true;
	}
}

/* Parse tool line: path:line:text or path:line:col:text.
 * msg_off_out (optional) is a byte offset into text for the message. */
static bool job_parse_colon_hit(char *text, char *path_out, size_t path_cap,
	int *line_out, int *col_out, size_t *msg_off_out) {
	size_t i = 0;
	int line = 0;
	int col = 1;

	if (text == NULL || *text == 0 || path_out == NULL || line_out == NULL || col_out == NULL) {
		return false;
	}
	const char[..] tv = ranged(text, strlen(text));
	char[..] pv = ranged(path_out, path_cap);
#ifdef _WIN32
	/* Skip drive letter in C:\path:line:… (jem.c compile_parse_colon_diag). */
	if (len(tv) >= 3 &&
		((tv[0] >= 'A' && tv[0] <= 'Z') || (tv[0] >= 'a' && tv[0] <= 'z')) &&
		tv[1] == ':' && (tv[2] == '\\' || tv[2] == '/')) {
		i = 2;
	}
#endif
	while (i < len(tv) && tv[i] != ':') {
		i++;
	}
	if (i == 0 || i >= len(tv) || tv[i] != ':') {
		return false;
	}
	size_t path_end = i;
	if (path_end >= path_cap) {
		return false;
	}
	memcpy(path_out, text, path_end);
	pv[path_end] = 0;
	i++;
	size_t j = i;
	while (j < len(tv) && tv[j] >= '0' && tv[j] <= '9') {
		line = line * 10 + (tv[j] - '0');
		j++;
	}
	if (line == 0 || j >= len(tv) || tv[j] != ':') {
		return false;
	}
	j++;
	int parsed_col = 0;
	bool has_col = false;
	i = j;
	while (i < len(tv) && tv[i] >= '0' && tv[i] <= '9') {
		parsed_col = parsed_col * 10 + (tv[i] - '0');
		has_col = true;
		i++;
	}
	if (has_col && parsed_col > 0 && i < len(tv) && tv[i] == ':') {
		col = parsed_col;
		i++;
	} else {
		i = j;
	}
	*line_out = line;
	*col_out = col;
	if (msg_off_out != NULL) {
		*msg_off_out = i;
	}
	return true;
}

static Buffer *job_ensure_named(const char[..] name) {
	Buffer *buf = buffer_find_by_name(name);
	if (buf != NULL) {
		return buf;
	}
	buf = buffer_new();
	if (buf == NULL) {
		return NULL;
	}
	buf.set_name(name);
	if (!buffer_list_add(buf)) {
		return NULL;
	}
	return buffer_find_by_name(name);
}

static bool job_set_line1(Buffer *buf, char *text) {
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

static void job_present_buffer(Buffer *buf) {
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

static int job_fill_grep(Buffer *buf, char *raw, size_t n, char *pattern, bool truncated) {
	size_t off = 0;
	char path[JobPathMax] = {
		0 };
	char abs[JobPathMax] = {
		0 };
	char current_file[JobPathMax] = {
		0 };
	char linebuf[1024] = {
		0 };
	char summary[512] = {
		0 };
	char empty_msg[1] = {0};
	int match_count = 0;
	int file_count = 0;
	int last_line = 0;
	bool have_last = false;
	size_t msg_off = 0;
	int hit_line = 0;
	int hit_col = 0;

	if (buf == NULL) {
		return -1;
	}
	buf.clear();
	buf.set_file_name(str_empty());
	buf.lang_mode = LModeMarkdown;
	buf.soft_wrap = true;
	buf.is_changed = false;

	{
	const char[..] rv = ranged(raw != NULL ? raw : "", n);
	while (off < n) {
		size_t start = off;

		while (off < n && rv[off] != '\n') {
			off++;
		}
		size_t len_line = off - start;
		if (off < n && rv[off] == '\n') {
			off++;
		}
		if (len_line == 0) {
			continue;
		}
		if (len_line >= sizeof(linebuf)) {
			len_line = sizeof(linebuf) - 1;
		}
		memcpy(linebuf, raw + start, len_line);
		linebuf[len_line] = 0;
		if (len_line > 0 && linebuf[len_line - 1] == '\r') {
			linebuf[len_line - 1] = 0;
		}
		char *raw_line = linebuf;
		if (!job_parse_colon_hit(raw_line, path, sizeof(path), &hit_line, &hit_col, &msg_off)) {
			continue;
		}
		char *msg = raw_line + msg_off;
		if (*msg == 0) {
			msg = empty_msg;
		}
		if (strcmp(path, current_file) != 0) {
			snprintf(current_file, sizeof(current_file), "%s", path);
			have_last = false;
			if (match_count > 0) {
				if (buf.append_line("") == NULL) {
					return -1;
				}
			}
			{
				char header[JobPathMax + 8] = {
					0 };
				snprintf(header, sizeof(header), "## %s", path);
				if (buf.append_line(ranged(header, strlen(header))) == NULL) {
					return -1;
				}
			}
			file_count++;
		}
		if (have_last && last_line == hit_line) {
			continue;
		}
		{
			char out[768] = {
				0 };
			size_t mlen = strlen(msg);
			if (mlen > 512) {
				mlen = 512;
			}
			snprintf(out, sizeof(out), "L%d: ", hit_line);
			{
				size_t prefix = strlen(out);
				if (prefix + mlen >= sizeof(out)) {
					mlen = sizeof(out) - prefix - 1;
				}
				memcpy(out + prefix, msg, mlen);
				out[prefix + mlen] = 0;
			}
			Line *ln = buf.append_line(ranged(out, strlen(out)));
			if (ln == NULL) {
				return -1;
			}
			if (!job_abs_path(abs, sizeof(abs), path)) {
				snprintf(abs, sizeof(abs), "%s", path);
			}
			ln.metadata = job_loc_alloc(abs, hit_line, hit_col);
		}
		last_line = hit_line;
		have_last = true;
		match_count++;
	}
	}

	snprintf(summary, sizeof(summary), "# %d matches across %d files for `%s`",
		match_count, file_count, pattern != NULL ? pattern : "");
	if (!job_set_line1(buf, summary)) {
		return -1;
	}
	if (match_count == 0) {
		char msg_no[300] = {
			0 };
		snprintf(msg_no, sizeof(msg_no), "[no matches for: %s]",
			pattern != NULL ? pattern : "");
		if (buf.append_line(ranged(msg_no, strlen(msg_no))) == NULL) {
			return -1;
		}
	}
	if (truncated) {
		if (buf.append_line("[results truncated]") == NULL) {
			return -1;
		}
	}
	buf.is_changed = false;
	buf.cursor.line = 1;
	buf.cursor.offset = 0;
	buf.mark.line = 0;
	buf.mark.offset = 0;
	return match_count;
}

static int job_fill_compile(Buffer *buf, char *raw, size_t n, char *command, int exit_code,
	bool truncated) {
	size_t off = 0;
	char path[JobPathMax] = {
		0 };
	char abs[JobPathMax] = {
		0 };
	char linebuf[1024] = {
		0 };
	char summary[256] = {
		0 };
	int diag = 0;
	int errors = 0;
	int warnings = 0;
	int hit_line = 0;
	int hit_col = 0;

	if (buf == NULL) {
		return -1;
	}
	buf.clear();
	buf.set_file_name(str_empty());
	buf.lang_mode = LModeMarkdown;
	buf.soft_wrap = true;
	buf.is_changed = false;

	{
		char cmd_line[600] = {
			0 };
		snprintf(cmd_line, sizeof(cmd_line), "$ %s", command != NULL ? command : "");
		if (buf.append_line(ranged(cmd_line, strlen(cmd_line))) == NULL) {
			return -1;
		}
	}
	if (buf.append_line("") == NULL) {
		return -1;
	}
	{
		if (buf.append_line("## stdout") == NULL) {
			return -1;
		}
	}

	{
	const char[..] rv = ranged(raw != NULL ? raw : "", n);
	while (off <= n) {
		size_t start = off;

		if (off == n) {
			break;
		}
		while (off < n && rv[off] != '\n') {
			off++;
		}
		size_t len_line = off - start;
		if (off < n && rv[off] == '\n') {
			off++;
		}
		if (len_line >= sizeof(linebuf)) {
			len_line = sizeof(linebuf) - 1;
		}
		memcpy(linebuf, raw + start, len_line);
		linebuf[len_line] = 0;
		if (len_line > 0 && linebuf[len_line - 1] == '\r') {
			linebuf[len_line - 1] = 0;
			len_line--;
		}
		Line *ln = buf.append_line(ranged(linebuf, strlen(linebuf)));
		if (ln == NULL) {
			return -1;
		}
		if (linebuf[0] != 0 &&
			job_parse_colon_hit(linebuf, path, sizeof(path), &hit_line, &hit_col, NULL)) {
			diag++;
			{
				char *lower = linebuf;
				if (strstr(lower, "error") != NULL || strstr(lower, "Error") != NULL) {
					errors++;
				} else if (strstr(lower, "warning") != NULL || strstr(lower, "Warning") != NULL) {
					warnings++;
				}
			}
			if (!job_abs_path(abs, sizeof(abs), path)) {
				snprintf(abs, sizeof(abs), "%s", path);
			}
			ln.metadata = job_loc_alloc(abs, hit_line, hit_col);
		}
	}
	}

	if (truncated) {
		if (buf.append_line("") == NULL) {
			return -1;
		}
		{
			if (buf.append_line("[output truncated]") == NULL) {
				return -1;
			}
		}
	}

	snprintf(summary, sizeof(summary),
		"# compile exit=%d, diagnostics=%d, errors=%d, warnings=%d",
		exit_code, diag, errors, warnings);
	if (!job_set_line1(buf, summary)) {
		return -1;
	}
	buf.is_changed = false;
	buf.cursor.line = 1;
	buf.cursor.offset = 0;
	return diag;
}

static void job_finish(int exit_code) {
	char echo[256] = {
		0 };
	int kind = g_job_kind;

	bool truncated = len(g_job_buf) >= (size_t)JobOutCap;
	if (kind == (int)JobGrep) {
		Buffer *buf = job_ensure_named("*grep*");
		if (buf == NULL) {
			display_set_echo("[grep failed]");
		} else {
			bool was_ro = buf.is_readonly;
			buf.is_readonly = false;
			int matches = job_fill_grep(buf, ptr(g_job_buf), len(g_job_buf), g_job_arg0,
				truncated);
			if (matches < 0) {
				buf.is_readonly = was_ro;
				display_set_echo("[grep failed]");
			} else {
				buf.is_readonly = true;
				job_present_buffer(buf);
				if (matches == 1) {
					snprintf(echo, sizeof(echo), "[1 match]");
				} else {
					snprintf(echo, sizeof(echo), "[%d matches]", matches);
				}
				display_set_echo(echo);
			}
		}
	} else if (kind == (int)JobCompile) {
		Buffer *buf = job_ensure_named("*compile*");
		if (buf == NULL) {
			display_set_echo("[compile failed]");
		} else {
			bool was_ro = buf.is_readonly;
			buf.is_readonly = false;
			int diags = job_fill_compile(buf, ptr(g_job_buf), len(g_job_buf), g_job_arg0,
				exit_code, truncated);
			if (diags < 0) {
				buf.is_readonly = was_ro;
				display_set_echo("[compile failed]");
			} else {
				buf.is_readonly = true;
				job_present_buffer(buf);
				if (exit_code == 0) {
					snprintf(echo, sizeof(echo), "[compile ok: %d diagnostics]", diags);
				} else {
					snprintf(echo, sizeof(echo), "[compile exit %d: %d diagnostics]", exit_code, diags);
				}
				display_set_echo(echo);
			}
		}
	} else if (kind == (int)JobAgent) {
		if (g_agent_done != NULL) {
			g_agent_done(exit_code, ptr(g_job_buf), len(g_job_buf), truncated, g_job_arg0);
		} else {
			snprintf(echo, sizeof(echo), "[agent exit %d]", exit_code);
			display_set_echo(echo);
		}
	} else if (kind == (int)JobTags) {
		if (exit_code != 0) {
			if (len(g_job_err_buf) > 0 && ptr(g_job_err_buf) != NULL) {
				snprintf(echo, sizeof(echo), "[tags failed: %.200s]",
					ptr(g_job_err_buf));
			} else {
				snprintf(echo, sizeof(echo), "[tags failed: exit %d]",
					exit_code);
			}
			fs_remove(ranged(g_job_tags_temp, strlen(g_job_tags_temp)));
		} else if (!fs_rename(ranged(g_job_tags_temp, strlen(g_job_tags_temp)),
				ranged(g_job_tags_target, strlen(g_job_tags_target)))) {
			snprintf(echo, sizeof(echo), "[tags failed: cannot replace tags file]");
			fs_remove(ranged(g_job_tags_temp, strlen(g_job_tags_temp)));
		} else {
			snprintf(echo, sizeof(echo), "[tags ok: %s]", g_job_tags_target);
			g_job_tags_changed = true;
		}
		g_job_tags_temp[0] = 0;
		g_job_tags_target[0] = 0;
		display_set_echo(echo);
	} else {
		snprintf(echo, sizeof(echo), "[job done exit=%d]", exit_code);
		display_set_echo(echo);
	}
	job_bufs_reset();
	job_clear();
}

static bool job_start_argv(const char[..] program, const char[..] *argv, size_t nargs,
	const char[..] workdir, int kind) {
	char prog_path[JobPathMax] = {
		0 };
	Cmd *c = &g_job_cmd;

	if (g_job_kind != (int)JobNone) {
		display_set_echo("[busy: background job running]");
		return false;
	}
	if (nargs > (size_t)JobMaxArgs) {
		display_set_echo("[job: too many arguments]");
		return false;
	}
	job_bufs_reset();
	g_job_kind = kind;

	{
		bool lok = false;
		pool p {
			auto (found, ok) = os_look_path(&p, program);
			if (ok && len(found) > 0 && len(found) < sizeof(prog_path)) {
				snprintf(prog_path, sizeof(prog_path), "%.*s",
					(int)len(found), ptr(found));
				lok = true;
			}
		}
		if (!lok) {
			display_set_echo("[job: program not found]");
			g_job_kind = JobNone;
			return false;
		}
	}
	c.init(ranged(prog_path, strlen(prog_path)), argv, nargs);
	if (!c.dir(workdir)) {
		display_set_echo("[job: bad working directory]");
		job_clear();
		return false;
	}
	{
		auto (ef, ok) = c.pipe(StdErr);
		if (!ok) {
			display_set_echo("[job: stderr pipe failed]");
			job_clear();
			return false;
		}
		g_job_err = ef;
		g_job_err_open = true;
	}
	{
		auto (pf, ok) = c.pipe(StdOut);
		if (!ok) {
			display_set_echo("[job: pipe failed]");
			job_clear();
			return false;
		}
		g_job_out = pf;
		g_job_out_open = true;
	}
	if (!c.start()) {
		display_set_echo("[job: start failed]");
		job_clear();
		return false;
	}
	display_set_echo("[running...] (C-g to cancel)");
	return true;
}

void job_init() {
	g_last_compile[0] = 0;
	snprintf(g_last_compile, sizeof(g_last_compile), "make -k");
	job_clear();
}

bool job_running() {
	return g_job_kind != (int)JobNone;
}

bool job_is_agent() {
	return g_job_kind == (int)JobAgent;
}

void job_set_agent_done(void (*fn)(int exit_code, char *raw, size_t n, bool truncated,
	char *cmd)) {
	g_agent_done = fn;
}

bool job_cancel() {
	int kind = g_job_kind;
	if (!job_running()) {
		return false;
	}
	g_job_cmd.close();
	if (kind == (int)JobTags && g_job_tags_temp[0] != 0) {
		fs_remove(ranged(g_job_tags_temp, strlen(g_job_tags_temp)));
		g_job_tags_temp[0] = 0;
		g_job_tags_target[0] = 0;
	}
	job_bufs_reset();
	job_clear();
	display_set_echo("[cancelled]");
	return true;
}

bool job_take_tags_changed() {
	bool changed = g_job_tags_changed;
	g_job_tags_changed = false;
	return changed;
}

bool job_start_tags(char *ctags, char *root, char *target, char *temp,
	char *exclude_name) {
	char exclude_arg[JobPathMax + 16] = {0};
	if (ctags == NULL || root == NULL || target == NULL || temp == NULL ||
		exclude_name == NULL) {
		return false;
	}
	if (g_job_kind != (int)JobNone) {
		display_set_echo("[busy: background job running]");
		fs_remove(ranged(temp, strlen(temp)));
		return false;
	}
	snprintf(exclude_arg, sizeof(exclude_arg), "--exclude=%s", exclude_name);
	{
		const char[..] excludev = ranged(exclude_arg, strlen(exclude_arg));
		const char[..] tempv = ranged(temp, strlen(temp));
		const char[..] argv[11] = {
			"--options=NONE", "-R", "--exclude=.git", excludev,
			"--exclude=.jem-tags-*", "--output-format=json",
			"--fields=+nKSzastP", "--extras=+q", "-f", tempv, ".",
		};
		snprintf(g_job_tags_target, sizeof(g_job_tags_target), "%s", target);
		snprintf(g_job_tags_temp, sizeof(g_job_tags_temp), "%s", temp);
		bool ok = job_start_argv(ranged(ctags, strlen(ctags)), argv, 11,
			ranged(root, strlen(root)), JobTags);
		if (!ok) {
			fs_remove(ranged(temp, strlen(temp)));
			g_job_tags_temp[0] = 0;
			g_job_tags_target[0] = 0;
			return false;
		}
	}
	display_set_echo("[building tags...] (C-g to cancel)");
	return true;
}

char *job_last_compile_command() {
	return g_last_compile;
}

bool job_start_grep(char *pattern) {
	if (pattern == NULL || *pattern == 0) {
		display_set_echo("[empty grep pattern]");
		return false;
	}
	snprintf(g_job_arg0, sizeof(g_job_arg0), "%s", pattern);
	if (!job_project_root(g_job_root, sizeof(g_job_root))) {
		display_set_echo("[grep: no project root]");
		return false;
	}
	const char[..] patv = ranged(g_job_arg0, strlen(g_job_arg0));
	const char[..] rootv = ranged(g_job_root, strlen(g_job_root));
	pool p {
		auto (found, ok) = os_look_path(&p, "rg");
		(void)found;
		if (ok) {
			const char[..] argv_rg[6] = {
				"-n", "--column", "--no-heading", "--color=never", patv, ".",
			};
			return job_start_argv("rg", argv_rg, 6, rootv, JobGrep);
		}
		auto (gfound, gok) = os_look_path(&p, "grep");
		(void)gfound;
		if (!gok) {
			display_set_echo("[grep: need rg or grep on PATH]");
			return false;
		}
		const char[..] argv_grep[3] = {"-rn", patv, "."};
		return job_start_argv("grep", argv_grep, 3, rootv, JobGrep);
	}
}

/* Shell one-shot used by compile and agent. empty_msg / root_msg are echo strings.
 * workdir non-empty pins cwd; otherwise job_project_root(current buffer). */
static bool job_start_shell(char *command, int kind, const char *empty_msg,
	const char *root_msg, const char *workdir) {
	char sh[JobPathMax] = {
		0 };
	if (command == NULL || *command == 0) {
		display_set_echo(ranged(empty_msg, strlen(empty_msg)));
		return false;
	}
	snprintf(g_job_arg0, sizeof(g_job_arg0), "%s", command);
	if (workdir != NULL && *workdir != 0) {
		snprintf(g_job_root, sizeof(g_job_root), "%s", workdir);
	} else if (!job_project_root(g_job_root, sizeof(g_job_root))) {
		display_set_echo(ranged(root_msg, strlen(root_msg)));
		return false;
	}
#ifdef _WIN32
	{
		auto (have, comspec) = os_env("COMSPEC");
		if (have && len(comspec) > 0) {
			snprintf(sh, sizeof(sh), "%.*s", (int)len(comspec), ptr(comspec));
		} else {
			bool ok = false;
			pool p {
				auto (found, lok) = os_look_path(&p, "cmd.exe");
				if (lok && len(found) > 0 && len(found) < sizeof(sh)) {
					snprintf(sh, sizeof(sh), "%.*s",
						(int)len(found), ptr(found));
					ok = true;
				}
			}
			if (!ok) {
				display_set_echo("[job: COMSPEC/cmd.exe not found]");
				return false;
			}
		}
		const char[..] argv[2] = {
			"/C", ranged(g_job_arg0, strlen(g_job_arg0)),
		};
		return job_start_argv(ranged(sh, strlen(sh)), argv, 2,
			ranged(g_job_root, strlen(g_job_root)), kind);
	}
#else
	{
		bool ok = false;
		pool p {
			auto (found, lok) = os_look_path(&p, "/bin/sh");
			if (lok && len(found) > 0 && len(found) < sizeof(sh)) {
				snprintf(sh, sizeof(sh), "%.*s",
					(int)len(found), ptr(found));
				ok = true;
			}
		}
		if (!ok) {
			display_set_echo("[job: /bin/sh not found]");
			return false;
		}
		const char[..] argv[2] = {
			"-c", ranged(g_job_arg0, strlen(g_job_arg0)),
		};
		return job_start_argv(ranged(sh, strlen(sh)), argv, 2,
			ranged(g_job_root, strlen(g_job_root)), kind);
	}
#endif
}

bool job_start_compile(char *command) {
	if (command != NULL && *command != 0) {
		snprintf(g_last_compile, sizeof(g_last_compile), "%s", command);
	}
	return job_start_shell(command, JobCompile, "[empty compile command]",
		"[compile: no project root]", NULL);
}

bool job_start_agent(char *command, char *workdir) {
	return job_start_shell(command, JobAgent, "[empty agent command]",
		"[agent: no project root]", workdir);
}

/* job_cursor_loc: jump target on the current *grep* or *compile* line. */
bool job_cursor_loc(char *path_out, size_t path_cap, int *line_out, int *col_out) {
	Buffer *buf = buffer_current();
	Window *w = window_current();

	if (buf == NULL || w == NULL || path_out == NULL || path_cap < 2 || line_out == NULL || col_out == NULL) {
		return false;
	}
	if (len(buf.name) == 0) {
		return false;
	}
	if (!buf.name.eq("*grep*") && !buf.name.eq("*compile*") && !buf.name.eq("*home*")) {
		return false;
	}
	Line *line = buf.line(w.cursor.line);
	if (line == NULL || line.metadata == NULL) {
		return false;
	}
	JobLocHead *h = (JobLocHead *)line.metadata;
	char *p = job_loc_path(h);
	if (p == NULL || *p == 0) {
		return false;
	}
	if (strlen(p) >= path_cap) {
		return false;
	}
	snprintf(path_out, path_cap, "%s", p);
	*line_out = h.line;
	*col_out = h.column;
	return true;
}

bool job_visit_at_point() {
	char path[JobPathMax] = {
		0 };
	int line = 0;
	int col = 0;
	Window *w = window_current();
	if (!job_cursor_loc(path, sizeof(path), &line, &col)) {
		return false;
	}
	if (w != NULL) {
		markring_push(w.cursor);
	}
	return file_visit_location(ranged(path, strlen(path)), line, col);
}

static bool job_read_ready(File *file) {
	char chunk[4096] = {0};
	if (file == &g_job_out) {
		auto (n, ok) = g_job_out.read(ranged(chunk, sizeof(chunk)));
		return ok && n > 0 && job_accum_append(ranged(chunk, (size_t)n));
	}
	if (file == &g_job_err) {
		auto (n, ok) = g_job_err.read(ranged(chunk, sizeof(chunk)));
		return ok && n > 0 && job_err_append(ranged(chunk, (size_t)n));
	}
	return false;
}

void job_poll() {
	Poll pol = {
		0 };
	int exit_code = 0;
	bool done = false;

	if (!job_running()) {
		return;
	}
	pol.init();
	if (g_job_out_open && file_fd(&g_job_out) >= 0) {
		pol.add_file(&g_job_out, PollIn);
	}
	if (g_job_err_open && file_fd(&g_job_err) >= 0) {
		pol.add_file(&g_job_err, PollIn);
	}
	pol.add_cmd(&g_job_cmd);
	{
		auto (ready, ok) = pol.wait(0);
		if (!ok) {
			pol.close();
			return;
		}
		if (ready > 0) {
			int i = 0;
			for (; i < pol.ready_count(); i++) {
				auto (file, events) = pol.ready_file(i);
				Cmd *jc = pol.ready_cmd(i);
				(void)events;
				(void)job_read_ready(file);
				if (jc != NULL) {
					done = true;
				}
			}
		}
	}
	pol.close();
	if (!done) {
		return;
	}
	{
		auto (code, ok) = g_job_cmd.wait();
		if (ok) {
			exit_code = code;
		}
	}
	for (;;) {
		Poll drain = {0};
		bool read_any = false;
		drain.init();
		if (g_job_out_open && file_fd(&g_job_out) >= 0) {
			drain.add_file(&g_job_out, PollIn);
		}
		if (g_job_err_open && file_fd(&g_job_err) >= 0) {
			drain.add_file(&g_job_err, PollIn);
		}
		auto (ready, ok) = drain.wait(0);
		if (ok && ready > 0) {
			int i = 0;
			for (; i < drain.ready_count(); i++) {
				auto (file, events) = drain.ready_file(i);
				(void)events;
				if (job_read_ready(file)) {
					read_any = true;
				}
			}
		}
		drain.close();
		if (!read_any) {
			break;
		}
	}
	if ((g_job_kind == (int)JobCompile || g_job_kind == (int)JobAgent) &&
		len(g_job_err_buf) > 0) {
		if (len(g_job_buf) > 0) {
			(void)job_accum_append("\n");
		}
		(void)job_accum_append(ranged(ptr(g_job_err_buf), len(g_job_err_buf)));
	}
	job_finish(exit_code);
}
