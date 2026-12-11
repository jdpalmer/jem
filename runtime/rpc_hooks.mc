// runtime/rpc_hooks.mc - control-plane query hooks (command.list, buffer.*).
#include "rpc"
#include "json"
#include "buffer"
#include "window"
#include "str"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

static JsonValue* hook_json_i64(Pool* p, int64_t n) {
	char buf[32] = {
		0
	};
	char* w = buf + sizeof(buf) - 1;
	*w = 0;
	uint64_t v = n < 0 ? (uint64_t)(-(n + 1)) + 1 : (uint64_t)n;
	do {
		w--;
		*w = (char)('0' + (v % 10));
		v = v / 10;
	} while (v != 0);
	if (n < 0) {
		w--;
		*w = '-';
	}
	return json_number(p, ranged(w, (size_t)(buf + sizeof(buf) - 1 - w)));
}

static JsonValue* rpc_hook_command_list(Pool* p, const char** err) {
	JsonValue* arr = json_array(p);
	if (arr == NULL) {
		if (err != NULL) {
			*err = "out of memory";
		}
		return NULL;
	}
	for (int i = 0; i < g_cmd_count; i++) {
		JsonValue* obj = json_object(p);
		char namebuf[128] = {
			0
		};
		char docbuf[256] = {
			0
		};
		const char[..] nm = g_cmds[i].name;
		const char[..] doc = g_cmds[i].doc;
		if (obj == NULL) {
			if (err != NULL) {
				*err = "out of memory";
			}
			return NULL;
		}
		snprintf(namebuf, sizeof(namebuf), "%.*s", (int)len(nm), ptr(nm));
		snprintf(docbuf, sizeof(docbuf), "%.*s", (int)len(doc), ptr(doc));
		if (!obj.set(p, "name", json_string(p, str_from_cstr(namebuf))) ||
			!obj.set(p, "doc", json_string(p, str_from_cstr(docbuf))) ||
			!arr.push(p, obj)) {
			if (err != NULL) {
				*err = "out of memory";
			}
			return NULL;
		}
	}
	return arr;
}

static JsonValue* rpc_buffer_json(Pool* p, Buffer* buf, bool detail) {
	if (buf == NULL) {
		return json_null(p);
	}
	JsonValue* obj = json_object(p);
	char namebuf[256] = {
		0
	};
	char pathbuf[4096] = {
		0
	};
	if (obj == NULL) {
		return NULL;
	}
	snprintf(namebuf, sizeof(namebuf), "%.*s", (int)len(buf.name), ptr(buf.name));
	snprintf(pathbuf, sizeof(pathbuf), "%.*s", (int)len(buf.file_name), ptr(buf.file_name));
	if (!obj.set(p, "name", json_string(p, str_from_cstr(namebuf))) ||
		!obj.set(p, "path", json_string(p, str_from_cstr(pathbuf))) ||
		!obj.set(p, "modified", json_bool(p, buf.is_changed)) ||
		!obj.set(p, "readonly", json_bool(p, buf.is_readonly))) {
		return NULL;
	}
	if (detail) {
		Window* w = window_current();
		Location cur = buf.cursor;
		Location mark = buf.mark;
		if (w != NULL && w.buffer == buf) {
			cur = w.cursor;
			mark = w.mark;
		}
		if (!obj.set(p, "line", hook_json_i64(p, cur.line)) ||
			!obj.set(p, "offset", hook_json_i64(p, (int64_t)cur.offset)) ||
			!obj.set(p, "mark_line", hook_json_i64(p, mark.line)) ||
			!obj.set(p, "mark_offset", hook_json_i64(p, (int64_t)mark.offset)) ||
			!obj.set(p, "lines", hook_json_i64(p, buf.line_count_i()))) {
			return NULL;
		}
	}
	return obj;
}

static JsonValue* rpc_hook_buffer_list(Pool* p, const char** err) {
	JsonValue* arr = json_array(p);
	if (arr == NULL) {
		if (err != NULL) {
			*err = "out of memory";
		}
		return NULL;
	}
	for (size_t i = 0; i < len(buffer_all); i++) {
		JsonValue* one = rpc_buffer_json(p, buffer_all[i], false);
		if (one == NULL || !arr.push(p, one)) {
			if (err != NULL) {
				*err = "out of memory";
			}
			return NULL;
		}
	}
	return arr;
}

static JsonValue* rpc_hook_dispatch(Pool* p, const char* method, const JsonValue* params, const char** err) {
	(void)params;
	if (err != NULL) {
		*err = NULL;
	}
	if (method == NULL) {
		if (err != NULL) {
			*err = "missing method";
		}
		return NULL;
	}
	if (strcmp(method, "command.list") == 0) {
		return rpc_hook_command_list(p, err);
	}
	if (strcmp(method, "buffer.list") == 0) {
		return rpc_hook_buffer_list(p, err);
	}
	if (strcmp(method, "buffer.current") == 0) {
		return rpc_buffer_json(p, buffer_current(), true);
	}
	if (strcmp(method, "buffer.get") == 0) {
		const char[..] name = {
			0
		};
		bool has_name = false;
		if (params != NULL && params.kind() == JsonObject) {
			auto (name_v, found) = params.get("name");
			if (found) {
				auto (s, sok) = name_v.as_string();
				if (sok) {
					name = s;
					has_name = true;
				}
			}
		}
		{
			Buffer* buf = (!has_name || len(name) == 0)
				? buffer_current()
				: buffer_find_by_name(name);
			if (buf == NULL && has_name && len(name) > 0) {
				buf = buffer_find_by_label(name);
			}
			if (buf == NULL) {
				if (err != NULL) {
					*err = "buffer not found";
				}
				return NULL;
			}
			return rpc_buffer_json(p, buf, true);
		}
	}
	if (strcmp(method, "suggestion.take") == 0) {
		JsonValue* one = agent_suggestion_take(p);
		if (one == NULL) {
			if (err != NULL) {
				*err = "out of memory";
			}
			return NULL;
		}
		return one;
	}
	if (err != NULL) {
		*err = "Method not found";
	}
	return NULL;
}

void runtime_rpc_install_hooks() {
	rpc_set_hook(rpc_hook_dispatch);
}
