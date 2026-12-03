// runtime/rpc_exec.mc - args-first command.run helpers (non-interactive).
import "rpc";
import "json";
import "buffer";
import "window";
import "file";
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

static const char *args_string(const JsonValue *args, const char *a, const char *b) {
	if (args == NULL) {
		return NULL;
	}
	if (a != NULL) {
		const JsonValue *v = json_object_get(args, a);
		if (v != NULL && json_type(v) == JSON_STRING) {
			return json_string_value(v);
		}
	}
	if (b != NULL) {
		const JsonValue *v = json_object_get(args, b);
		if (v != NULL && json_type(v) == JSON_STRING) {
			return json_string_value(v);
		}
	}
	return NULL;
}

static bool args_bool(const JsonValue *args, const char *key, bool *out) {
	if (args == NULL || key == NULL || out == NULL) {
		return false;
	}
	{
		const JsonValue *v = json_object_get(args, key);
		if (v == NULL || json_type(v) != JSON_BOOL) {
			return false;
		}
		return json_bool_value(v, out);
	}
}

static bool args_line(const JsonValue *args, int *out) {
	double n = 0;
	if (args == NULL || out == NULL) {
		return false;
	}
	{
		const JsonValue *v = json_object_get(args, "line");
		if (v == NULL) {
			v = json_object_get(args, "n");
		}
		if (v != NULL && json_number_value(v, &n)) {
			*out = (int)n;
			return *out >= 1;
		}
	}
	{
		const char *s = args_string(args, "text", "value");
		char buf[64] = {0};
		int line = 0;
		size_t i = 0;
		if (s == NULL || *s == 0) {
			return false;
		}
		snprintf(buf, sizeof(buf), "%s", s);
		{
			size_t blen = strlen(buf);
			for (; i < blen; i++) {
				char c = buf[i];
				if (c < '0' || c > '9') {
					return false;
				}
				line = line * 10 + (c - '0');
				if (line < 1) {
					return false;
				}
			}
		}
		*out = line;
		return true;
	}
}

/* Returns true if this command was handled via args (ok or error in *err). */
bool runtime_rpc_try_args(const char *name, const JsonValue *args, const char **err) {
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
		const char *path = args_string(args, "path", "text");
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
		const char *path = args_string(args, "path", "text");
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
		const char *path = args_string(args, "path", "text");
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
		const char *pat = args_string(args, "text", "pattern");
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
		const char *cmd = args_string(args, "text", "command");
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
		const char *cmd = args_string(args, "text", "command");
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
		if (!args_line(args, &line)) {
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
		const char *tag = args_string(args, "text", "name");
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
		const char *pat = args_string(args, "text", "pattern");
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
	if (err != NULL) {
		*err = "args not supported for command";
	}
	return true;
}
