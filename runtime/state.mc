// runtime/state.mc — ~/.jem-state.json bookmarks + recent files.
import "json";
import "os";
import "fs";
import "file";
import "str";

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
	StatePathMax = 4096,
	StateBookmarksMax = 256,
	StateRecentMax = 32,
	StateFileMax = 256 * 1024
};

static char g_bookmarks[StateBookmarksMax][StatePathMax];
static int g_nbookmarks;
static char g_recent[StateRecentMax][StatePathMax];
static int g_nrecent;
static bool state_path_file(char *out, size_t cap) {
	{
		auto (ok, val) = os_env("JEM_STATE_FILE");
		if (ok && len(val) > 0) {
			if (len(val) >= cap) {
				return false;
			}
			snprintf(out, cap, "%.*s", (int)len(val), ptr(val));
			return true;
		}
	}
	pool p {
		auto (home, ok) = os_home(&p);
		if (!ok || len(home) == 0) {
			return false;
		}
		int wn = snprintf(out, cap, "%.*s/.jem-state.json",
			(int)len(home), ptr(home));
		return wn >= 0 && (size_t)wn < cap;
	}
}

static bool state_path_exists(const char *path) {
	if (path == NULL || *path == 0) {
		return false;
	}
	auto (info, ok) = fs_stat(ranged(path, strlen(path)));
	return ok && info.kind == KindFile;
}

static bool state_copy_path(char *dst, size_t cap, const char *src) {
	if (dst == NULL || cap < 2 || src == NULL || *src == 0) {
		return false;
	}
	if (strlen(src) >= cap) {
		return false;
	}
	snprintf(dst, cap, "%s", src);
	return true;
}

static bool state_resolve_into(char *dst, size_t cap, const char[..] path) {
	if (file_resolve_path(dst, cap, path)) {
		return true;
	}
	if (len(path) == 0 || len(path) >= cap) {
		return false;
	}
	snprintf(dst, cap, "%.*s", (int)len(path), ptr(path));
	return true;
}

static int state_bookmark_index(const char *path) {
	if (path == NULL || *path == 0) {
		return -1;
	}
	int i = 0;
	for (; i < g_nbookmarks; i++) {
		if (strcmp(g_bookmarks[i], path) == 0) {
			return i;
		}
	}
	return -1;
}

static void state_sort_bookmarks() {
	int i = 1;
	for (; i < g_nbookmarks; i++) {
		char tmp[StatePathMax] = {0};
		int j = i;
		snprintf(tmp, sizeof(tmp), "%s", g_bookmarks[i]);
		while (j > 0 && strcmp(g_bookmarks[j - 1], tmp) > 0) {
			snprintf(g_bookmarks[j], sizeof(g_bookmarks[j]), "%s", g_bookmarks[j - 1]);
			j--;
		}
		snprintf(g_bookmarks[j], sizeof(g_bookmarks[j]), "%s", tmp);
	}
}

static bool state_read_file(char *path, char[..] *out) {
	FILE *fp = fopen(path, "r");
	if (fp == NULL) {
		return false;
	}
	defer fclose(fp);
	for (;;) {
		char chunk[4096] = {0};
		size_t got = fread(chunk, 1, sizeof(chunk), fp);
		if (got == 0) {
			break;
		}
		if (len(*out) + got + 1 > (size_t)StateFileMax) {
			return false;
		}
		if (!str_append(out, ranged(chunk, got))) {
			return false;
		}
	}
	if (ptr(*out) == NULL) {
		return true;
	}
	if (!str_reserve(out, len(*out) + 1)) {
		return false;
	}
	{
		char[..] z = ranged(ptr(*out), len(*out) + 1, cap(*out));
		z[len(*out)] = 0;
	}
	return true;
}

static bool state_write_file(char *path, const char *text) {
	if (path == NULL || text == NULL) {
		return false;
	}
	FILE *fp = fopen(path, "w");
	if (fp == NULL) {
		return false;
	}
	defer fclose(fp);
	size_t n = strlen(text);
	return fwrite(text, 1, n, fp) == n;
}

bool state_save() {
	char path[StatePathMax] = {0};
	if (!state_path_file(path, sizeof(path))) {
		return false;
	}
	JsonValue *root = json_new_object();
	JsonValue *bookmarks = json_new_array();
	JsonValue *recent = json_new_array();
	if (root == NULL || bookmarks == NULL || recent == NULL) {
		json_free(root);
		json_free(bookmarks);
		json_free(recent);
		return false;
	}
	int i = 0;
	for (; i < g_nbookmarks; i++) {
		JsonValue *s = json_new_string(g_bookmarks[i]);
		if (s == NULL || !json_array_append(bookmarks, s)) {
			json_free(s);
			json_free(root);
			json_free(bookmarks);
			json_free(recent);
			return false;
		}
	}
	i = 0;
	for (; i < g_nrecent; i++) {
		JsonValue *s = json_new_string(g_recent[i]);
		if (s == NULL || !json_array_append(recent, s)) {
			json_free(s);
			json_free(root);
			json_free(bookmarks);
			json_free(recent);
			return false;
		}
	}
	if (!json_object_set(root, "bookmarks", bookmarks)) {
		json_free(root);
		json_free(bookmarks);
		json_free(recent);
		return false;
	}
	if (!json_object_set(root, "recent", recent)) {
		json_free(root);
		json_free(recent);
		return false;
	}
	char *text = json_stringify(root);
	json_free(root);
	if (text == NULL) {
		return false;
	}
	bool ok = state_write_file(path, text);
	free(text);
	return ok;
}

/* Drop bookmarks/recent entries whose paths are not existing files. */
bool state_prune() {
	bool changed = false;
	int w = 0;
	int i = 0;
	for (; i < g_nbookmarks; i++) {
		if (state_path_exists(g_bookmarks[i])) {
			if (w != i) {
				snprintf(g_bookmarks[w], sizeof(g_bookmarks[w]), "%s", g_bookmarks[i]);
			}
			w++;
		} else {
			changed = true;
		}
	}
	g_nbookmarks = w;

	w = 0;
	i = 0;
	for (; i < g_nrecent; i++) {
		if (state_path_exists(g_recent[i])) {
			if (w != i) {
				snprintf(g_recent[w], sizeof(g_recent[w]), "%s", g_recent[i]);
			}
			w++;
		} else {
			changed = true;
		}
	}
	g_nrecent = w;
	if (changed) {
		(void)state_save();
	}
	return changed;
}

static void state_load_bookmarks_arr(const JsonValue *arr) {
	g_nbookmarks = 0;
	if (arr == NULL || json_type(arr) != JSON_ARRAY) {
		return;
	}
	size_t i = 0;
	size_t count = json_array_size(arr);
	for (; i < count && g_nbookmarks < StateBookmarksMax; i++) {
		const JsonValue *item = json_array_get(arr, i);
		char resolved[StatePathMax] = {0};
		if (item == NULL || json_type(item) != JSON_STRING) {
			continue;
		}
		const char *s = json_string_value(item);
		if (s == NULL || *s == 0) {
			continue;
		}
		if (!state_resolve_into(resolved, sizeof(resolved), ranged(s, strlen(s)))) {
			continue;
		}
		if (!state_copy_path(g_bookmarks[g_nbookmarks], StatePathMax, resolved)) {
			continue;
		}
		g_nbookmarks++;
	}
}

static void state_load_recent_arr(const JsonValue *arr) {
	g_nrecent = 0;
	if (arr == NULL || json_type(arr) != JSON_ARRAY) {
		return;
	}
	size_t i = 0;
	size_t count = json_array_size(arr);
	for (; i < count && g_nrecent < StateRecentMax; i++) {
		const JsonValue *item = json_array_get(arr, i);
		char resolved[StatePathMax] = {0};
		if (item == NULL || json_type(item) != JSON_STRING) {
			continue;
		}
		const char *s = json_string_value(item);
		if (s == NULL || *s == 0) {
			continue;
		}
		if (!state_resolve_into(resolved, sizeof(resolved), ranged(s, strlen(s)))) {
			continue;
		}
		if (!state_copy_path(g_recent[g_nrecent], StatePathMax, resolved)) {
			continue;
		}
		g_nrecent++;
	}
}

void state_load() {
	char path[StatePathMax] = {0};
	char[..] data = {0};
	JsonError err = {0};

	g_nbookmarks = 0;
	g_nrecent = 0;
	if (!state_path_file(path, sizeof(path))) {
		return;
	}
	if (!state_read_file(path, &data)) {
		str_free(&data);
		return;
	}
	if (ptr(data) == NULL || len(data) == 0) {
		str_free(&data);
		return;
	}
	JsonValue *root = json_parse_n(ptr(data), len(data), &err);
	str_free(&data);
	if (root == NULL || json_type(root) != JSON_OBJECT) {
		json_free(root);
		return;
	}
	{
		size_t i = 0;
		size_t count = json_object_size(root);
		for (; i < count; i++) {
			const char *key = json_object_key_at(root, i);
			const JsonValue *val = json_object_value_at(root, i);
			if (key == NULL || val == NULL) {
				continue;
			}
			if (strcmp(key, "bookmarks") == 0) {
				state_load_bookmarks_arr(val);
			} else if (strcmp(key, "recent") == 0) {
				state_load_recent_arr(val);
			}
		}
	}
	json_free(root);
	state_sort_bookmarks();
	(void)state_prune();
}

bool state_path_bookmarked(const char[..] path) {
	char resolved[StatePathMax] = {0};
	if (len(path) == 0) {
		return false;
	}
	if (!state_resolve_into(resolved, sizeof(resolved), path)) {
		return false;
	}
	return state_bookmark_index(resolved) >= 0;
}

/* added=true when bookmarked; ok=false on missing path / capacity / resolve fail. */
(bool, bool) state_bookmark_toggle(const char[..] path) {
	char resolved[StatePathMax] = {0};
	if (len(path) == 0) {
		return (false, false);
	}
	if (!state_resolve_into(resolved, sizeof(resolved), path)) {
		return (false, false);
	}
	if (!state_path_exists(resolved)) {
		return (false, false);
	}
	int idx = state_bookmark_index(resolved);
	if (idx >= 0) {
		int i = idx;
		for (; i + 1 < g_nbookmarks; i++) {
			snprintf(g_bookmarks[i], sizeof(g_bookmarks[i]), "%s", g_bookmarks[i + 1]);
		}
		g_nbookmarks--;
		(void)state_save();
		return (false, true); /* removed */
	}
	if (g_nbookmarks >= StateBookmarksMax) {
		return (false, false);
	}
	if (!state_copy_path(g_bookmarks[g_nbookmarks], StatePathMax, resolved)) {
		return (false, false);
	}
	g_nbookmarks++;
	state_sort_bookmarks();
	(void)state_save();
	return (true, true); /* added */
}

void state_recent_push(const char[..] path) {
	char resolved[StatePathMax] = {0};
	if (len(path) == 0) {
		return;
	}
	if (!state_resolve_into(resolved, sizeof(resolved), path)) {
		return;
	}
	if (!state_path_exists(resolved)) {
		return;
	}
	/* Drop existing duplicate. */
	int i = 0;
	for (; i < g_nrecent; i++) {
		if (strcmp(g_recent[i], resolved) == 0) {
			int j = i;
			for (; j + 1 < g_nrecent; j++) {
				snprintf(g_recent[j], sizeof(g_recent[j]), "%s", g_recent[j + 1]);
			}
			g_nrecent--;
			break;
		}
	}
	if (g_nrecent >= StateRecentMax) {
		g_nrecent = StateRecentMax - 1;
	}
	i = g_nrecent;
	for (; i > 0; i--) {
		snprintf(g_recent[i], sizeof(g_recent[i]), "%s", g_recent[i - 1]);
	}
	snprintf(g_recent[0], sizeof(g_recent[0]), "%s", resolved);
	g_nrecent++;
	(void)state_save();
}

int state_bookmark_count() {
	return g_nbookmarks;
}

const char *state_bookmark_at(int i) {
	if (i < 0 || i >= g_nbookmarks) {
		return NULL;
	}
	return g_bookmarks[i];
}

int state_recent_count() {
	return g_nrecent;
}

const char *state_recent_at(int i) {
	if (i < 0 || i >= g_nrecent) {
		return NULL;
	}
	return g_recent[i];
}
