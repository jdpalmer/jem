// runtime/rpc_exec.mc - args-first command.run helpers (non-interactive).
import "rpc";
import "json";
import "buffer";
import "window";
import "file";
import "fs";
import "job";
import "tags";
import "display";
import "str";

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

static const char* args_string([[region]] Pool* p, const JsonValue* args, const char[..] a, const char[..] b) {
	if (p == NULL || args == NULL) {
		return NULL;
	}
	if (len(a) != 0) {
		auto (v, found) = args.get(a);
		if (found && v.kind() == JsonString) {
			auto (s, ok) = v.as_string();
			if (ok) {
				return p.cstr(s);
			}
		}
	}
	if (len(b) != 0) {
		auto (v, found) = args.get(b);
		if (found && v.kind() == JsonString) {
			auto (s, ok) = v.as_string();
			if (ok) {
				return p.cstr(s);
			}
		}
	}
	return NULL;
}

static bool args_bool(const JsonValue* args, const char[..] key, bool* out) {
	if (args == NULL || out == NULL) {
		return false;
	}
	auto (v, found) = args.get(key);
	if (!found || v.kind() != JsonBool) {
		return false;
	}
	auto (b, ok) = v.as_bool();
	if (!ok) {
		return false;
	}
	*out = b;
	return true;
}

static bool args_line([[region]] Pool* p, const JsonValue* args, int* out) {
	if (args == NULL || out == NULL) {
		return false;
	}
	{
		JsonValue* v = NULL;
		auto (line_v, lf) = args.get("line");
		auto (n_v, nf) = args.get("n");
		if (lf) {
			v = line_v;
		} else if (nf) {
			v = n_v;
		}
		if (v != NULL) {
			auto (n, ok) = v.as_i64();
			if (ok) {
				*out = (int)n;
				return *out >= 1;
			}
		}
	}
	const char* s = args_string(p, args, "text", "value");
	char buf[64] = {
		0
	};
	int line = 0;
	if (s == NULL || *s == 0) {
		return false;
	}
	snprintf(buf, sizeof(buf), "%s", s);
	size_t blen = strlen(buf);
	for (size_t i = 0; i < blen; i++) {
		char c = buf[i];
		if (c < '0' || c > '9') {
			return false;
		}
		line = line * 10 + (c - '0');
		if (line < 1) {
			return false;
		}
	}
	*out = line;
	return true;
}

static Buffer* args_find_buffer([[region]] Pool* p, const JsonValue* args) {
	const char* bname = args_string(p, args, "name", "buffer");
	if (bname == NULL || *bname == 0) {
		return buffer_current();
	}
	Buffer* buf = buffer_find_by_name(str_from_cstr(bname));
	if (buf == NULL) {
		buf = buffer_find_by_label(str_from_cstr(bname));
	}
	return buf;
}

static bool args_require_yes(const JsonValue* args, const char** err) {
	bool yes = false;
	if (!args_bool(args, "yes", &yes) || !yes) {
		if (err != NULL) {
			*err = "missing_arg:yes";
		}
		return false;
	}
	return true;
}

/* Returns true if this command was handled via args (ok or error in *err). */
bool runtime_rpc_try_args(const char *name, const JsonValue *args, const char **err) {
	pool p {
	if (err != NULL) {
		*err = NULL;
	}
	if (name == NULL || args == NULL) {
		if (err != NULL) {
			*err = "missing args";
		}
		return true;
	}
	if (strcmp(name, "find-file") == 0) {
		const char *path = args_string(&p, args, "path", "text");
		char pathbuf[4096] = {0};
		if (path == NULL || *path == 0) {
			if (err != NULL) {
				*err = "missing_arg:path";
			}
			return true;
		}
		snprintf(pathbuf, sizeof(pathbuf), "%s", path);
		(void)runtime_finish_ask_filename(AskFindFile, pathbuf);
		return true;
	}
	if (strcmp(name, "write-file") == 0) {
		const char *path = args_string(&p, args, "path", "text");
		bool yes = false;
		bool have_yes = args_bool(args, "yes", &yes);
		if (path == NULL || *path == 0) {
			if (err != NULL) {
				*err = "missing_arg:path";
			}
			return true;
		}
		{
			Buffer *b = buffer_current();
			const char[..] textv = ranged(path, strlen(path));
			if (b == NULL) {
				if (err != NULL) {
					*err = "no buffer";
				}
				return true;
			}
			if (file_needs_overwrite_confirm(b, textv)) {
				if (!have_yes || !yes) {
					if (err != NULL) {
						*err = "needs_confirm:overwrite";
					}
					return true;
				}
			}
			if (!file_save(b, textv)) {
				if (err != NULL) {
					*err = "write failed";
				}
				return true;
			}
			display_set_echo("Wrote file");
			return true;
		}
	}
	if (strcmp(name, "read-file") == 0) {
		const char *path = args_string(&p, args, "path", "text");
		char pathbuf[4096] = {0};
		if (path == NULL || *path == 0) {
			if (err != NULL) {
				*err = "missing_arg:path";
			}
			return true;
		}
		snprintf(pathbuf, sizeof(pathbuf), "%s", path);
		(void)runtime_finish_ask_filename(AskReadFile, pathbuf);
		return true;
	}
	if (strcmp(name, "grep") == 0) {
		const char *pat = args_string(&p, args, "text", "pattern");
		char buf[1024] = {0};
		if (pat == NULL || *pat == 0) {
			if (err != NULL) {
				*err = "missing_arg:text";
			}
			return true;
		}
		snprintf(buf, sizeof(buf), "%s", pat);
		job_start_grep(buf);
		return true;
	}
	if (strcmp(name, "compile") == 0) {
		const char *cmd = args_string(&p, args, "text", "command");
		char buf[1024] = {0};
		if (cmd == NULL || *cmd == 0) {
			if (err != NULL) {
				*err = "missing_arg:text";
			}
			return true;
		}
		snprintf(buf, sizeof(buf), "%s", cmd);
		job_start_compile(buf);
		return true;
	}
	if (strcmp(name, "spawn") == 0) {
		const char *cmd = args_string(&p, args, "text", "command");
		char buf[1024] = {0};
		if (cmd == NULL || *cmd == 0) {
			if (err != NULL) {
				*err = "missing_arg:text";
			}
			return true;
		}
		snprintf(buf, sizeof(buf), "%s", cmd);
		(void)cmd_spawn_run_prompted(buf);
		return true;
	}
	if (strcmp(name, "goto-line") == 0) {
		int line = 0;
		if (!args_line(&p, args, &line)) {
			if (err != NULL) {
				*err = "missing_arg:line";
			}
			return true;
		}
		if (!runtime_goto_line_number(line)) {
			if (err != NULL) {
				*err = "line out of range";
			}
		}
		return true;
	}
	if (strcmp(name, "goto-tag") == 0) {
		const char *tag = args_string(&p, args, "text", "name");
		char buf[256] = {0};
		if (tag == NULL || *tag == 0) {
			if (err != NULL) {
				*err = "missing_arg:text";
			}
			return true;
		}
		snprintf(buf, sizeof(buf), "%s", tag);
		tags_goto_name(ranged(buf, strlen(buf)));
		return true;
	}
	if (strcmp(name, "search-forward") == 0 || strcmp(name, "search-backward") == 0) {
		const char *pat = args_string(&p, args, "text", "pattern");
		char buf[1024] = {0};
		if (pat == NULL || *pat == 0) {
			if (err != NULL) {
				*err = "missing_arg:text";
			}
			return true;
		}
		snprintf(buf, sizeof(buf), "%s", pat);
		(void)cmd_run_prompted_search(strcmp(name, "search-forward") == 0, buf);
		return true;
	}
	if (strcmp(name, "switch-to-buffer") == 0) {
		const char *bname = args_string(&p, args, "name", "buffer");
		if (bname == NULL || *bname == 0) {
			if (err != NULL) {
				*err = "missing_arg:name";
			}
			return true;
		}
		{
			Buffer *buf = buffer_find_by_name(ranged(bname, strlen(bname)));
			if (buf == NULL) {
				buf = buffer_find_by_label(ranged(bname, strlen(bname)));
			}
			if (buf == NULL) {
				if (err != NULL) {
					*err = "buffer not found";
				}
				return true;
			}
			window_switch_buffer(buf);
			return true;
		}
	}
	if (strcmp(name, "kill-buffer") == 0) {
		Buffer *buf = args_find_buffer(&p, args);
		if (buf == NULL) {
			if (err != NULL) {
				*err = "buffer not found";
			}
			return true;
		}
		if (buf.is_scratch()) {
			if (err != NULL) {
				*err = "cannot kill *scratch*";
			}
			return true;
		}
		if (!args_require_yes(args, err)) {
			return true;
		}
		if (!editor_kill_buffer(buf)) {
			if (err != NULL) {
				*err = "cannot kill buffer";
			}
			return true;
		}
		display_set_echo("[buffer killed]");
		return true;
	}
	if (strcmp(name, "set-variable") == 0) {
		const char *vname = args_string(&p, args, "name", "variable");
		const char *value = args_string(&p, args, "value", "text");
		char nbuf[128] = {0};
		char vbuf[128] = {0};
		if (vname == NULL || *vname == 0) {
			if (err != NULL) {
				*err = "missing_arg:name";
			}
			return true;
		}
		if (value == NULL) {
			if (err != NULL) {
				*err = "missing_arg:value";
			}
			return true;
		}
		snprintf(nbuf, sizeof(nbuf), "%s", vname);
		snprintf(vbuf, sizeof(vbuf), "%s", value);
		if (!cmd_set_variable_value_from_text(nbuf, vbuf)) {
			if (err != NULL) {
				*err = "set-variable failed";
			}
		}
		return true;
	}
	if (strcmp(name, "save-buffer") == 0) {
		Buffer *b = buffer_current();
		bool yes = false;
		bool have_yes = args_bool(args, "yes", &yes);
		if (b == NULL) {
			if (err != NULL) {
				*err = "no buffer";
			}
			return true;
		}
		if (len(b.file_name) == 0) {
			if (err != NULL) {
				*err = "missing_arg:path";
			}
			return true;
		}
		if (file_needs_overwrite_confirm(b, "")) {
			if (!have_yes || !yes) {
				if (err != NULL) {
					*err = "needs_confirm:overwrite";
				}
				return true;
			}
		}
		if (!file_save(b, "")) {
			if (err != NULL) {
				*err = "write failed";
			}
			return true;
		}
		display_set_echo("Wrote file");
		return true;
	}
	if (strcmp(name, "revert-buffer") == 0) {
		Window *w = window_current();
		int line = 1;
		if (!args_require_yes(args, err)) {
			return true;
		}
		if (w != NULL) {
			line = w.cursor.line;
		}
		if (!file_reload_current(line)) {
			if (err != NULL) {
				*err = "revert failed";
			}
			return true;
		}
		display_set_echo("[Reverted]");
		return true;
	}
	if (strcmp(name, "delete-this-file") == 0) {
		Buffer *buf = buffer_current();
		char path[4096] = {0};
		if (!args_require_yes(args, err)) {
			return true;
		}
		if (buf == NULL || len(buf.file_name) == 0) {
			if (err != NULL) {
				*err = "no file associated with buffer";
			}
			return true;
		}
		snprintf(path, sizeof(path), "%.*s", (int)len(buf.file_name), ptr(buf.file_name));
		{
			auto (info, ok) = fs_stat(ranged(path, strlen(path)));
			if (!ok || info.kind != KindFile) {
				if (err != NULL) {
					*err = "no such file";
				}
				return true;
			}
		}
		if (!fs_remove(ranged(path, strlen(path)))) {
			if (err != NULL) {
				*err = "delete failed";
			}
			return true;
		}
		if (!buf.is_scratch()) {
			(void)editor_kill_buffer(buf);
		}
		display_set_echo("[deleted]");
		return true;
	}
	if (err != NULL) {
		*err = "args not supported for command";
	}
	return true;
	}
}
