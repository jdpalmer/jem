// runtime/rpc_hooks.mc - control-plane query hooks (command.list, buffer.*).
import "rpc";
import "json";
import "buffer";
import "window";
import "str";

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

[[provides]] static JsonValue *rpc_hook_command_list(const char **err) {
	JsonValue *arr = json_new_array();
	int i = 0;
	if (arr == NULL) {
		if (err != NULL) {
			*err = "out of memory";
		}
		return NULL;
	}
	for (; i < g_cmd_count; i++) {
		JsonValue *obj = json_new_object();
		char namebuf[128] = {0};
		char docbuf[256] = {0};
		const char[..] nm = g_cmds[i].name;
		const char[..] doc = g_cmds[i].doc;
		if (obj == NULL) {
			json_free(arr);
			if (err != NULL) {
				*err = "out of memory";
			}
			return NULL;
		}
		snprintf(namebuf, sizeof(namebuf), "%.*s", (int)len(nm), ptr(nm));
		snprintf(docbuf, sizeof(docbuf), "%.*s", (int)len(doc), ptr(doc));
		json_object_set(obj, "name", json_new_string(namebuf));
		json_object_set(obj, "doc", json_new_string(docbuf));
		json_array_append(arr, obj);
	}
	return arr;
}

[[provides]] static JsonValue *rpc_buffer_json(Buffer *buf, bool detail) {
	if (buf == NULL) {
		return json_new_null();
	}
	{
		JsonValue *obj = json_new_object();
		char namebuf[256] = {0};
		char pathbuf[4096] = {0};
		if (obj == NULL) {
			return NULL;
		}
		snprintf(namebuf, sizeof(namebuf), "%.*s", (int)len(buf.name), ptr(buf.name));
		snprintf(pathbuf, sizeof(pathbuf), "%.*s", (int)len(buf.file_name), ptr(buf.file_name));
		json_object_set(obj, "name", json_new_string(namebuf));
		json_object_set(obj, "path", json_new_string(pathbuf));
		json_object_set(obj, "modified", json_new_bool(buf.is_changed));
		json_object_set(obj, "readonly", json_new_bool(buf.is_readonly));
		if (detail) {
			Window *w = window_current();
			Location cur = buf.cursor;
			Location mark = buf.mark;
			if (w != NULL && w.buffer == buf) {
				cur = w.cursor;
				mark = w.mark;
			}
			json_object_set(obj, "line", json_new_number(cur.line));
			json_object_set(obj, "offset", json_new_number(cur.offset));
			json_object_set(obj, "mark_line", json_new_number(mark.line));
			json_object_set(obj, "mark_offset", json_new_number(mark.offset));
			json_object_set(obj, "lines", json_new_number(buf.line_count_i()));
		}
		return obj;
	}
}

[[provides]] static JsonValue *rpc_hook_buffer_list(const char **err) {
	JsonValue *arr = json_new_array();
	size_t i = 0;
	if (arr == NULL) {
		if (err != NULL) {
			*err = "out of memory";
		}
		return NULL;
	}
	for (; i < len(buffer_all); i++) {
		JsonValue *one = rpc_buffer_json(buffer_all[i], false);
		if (one == NULL) {
			json_free(arr);
			if (err != NULL) {
				*err = "out of memory";
			}
			return NULL;
		}
		json_array_append(arr, one);
	}
	return arr;
}

[[provides]] static JsonValue *rpc_hook_dispatch(const char *method, const JsonValue *params, const char **err) {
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
		return rpc_hook_command_list(err);
	}
	if (strcmp(method, "buffer.list") == 0) {
		return rpc_hook_buffer_list(err);
	}
	if (strcmp(method, "buffer.current") == 0) {
		return rpc_buffer_json(buffer_current(), true);
	}
	if (strcmp(method, "buffer.get") == 0) {
		const char *name = NULL;
		if (params != NULL && json_type(params) == JSON_OBJECT) {
			const JsonValue *name_v = json_object_get(params, "name");
			if (name_v != NULL && json_type(name_v) == JSON_STRING) {
				name = json_string_value(name_v);
			}
		}
		{
			Buffer *buf = (name == NULL || strlen(name) == 0)
				? buffer_current()
				: buffer_find_by_name(ranged(name, strlen(name)));
			if (buf == NULL && name != NULL && strlen(name) > 0) {
				buf = buffer_find_by_label(ranged(name, strlen(name)));
			}
			if (buf == NULL) {
				if (err != NULL) {
					*err = "buffer not found";
				}
				return NULL;
			}
			return rpc_buffer_json(buf, true);
		}
	}
	if (err != NULL) {
		*err = "Method not found";
	}
	return NULL;
}

void runtime_rpc_install_hooks() {
	rpc_set_hook(rpc_hook_dispatch);
}
