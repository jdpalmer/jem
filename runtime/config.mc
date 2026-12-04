// runtime/config.mc — ~/.jem.json variables + keybindings (jem.go/runtime/config.go).
// JSON DOM via the top-level json package (jem.c util_json).
import "json";
import "os";
import "str";

#include <ctype.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

enum {
	ConfigPathMax = 512,
	ConfigFileMax = 64 * 1024,
	ConfigKeyMax = 128,
	ConfigStrMax = 256
};

// config_parse_key_sequence parses Emacs-style chords (jem.go parseKeySequence).
(uint32_t, bool) config_parse_key_sequence(const char *s) {
	char buf[ConfigKeyMax] = {0};
	uint32_t code = 0;

	if (s == NULL) {
		return (0, false);
	}
	while (*s == ' ' || *s == '\t') {
		s++;
	}
	if (*s == 0) {
		return (0, false);
	}
	snprintf(buf, sizeof(buf), "%s", s);
	size_t n = strlen(buf);
	while (n > 0 && (buf[n - 1] == ' ' || buf[n - 1] == '\t')) {
		buf[--n] = 0;
	}
	char *space = strchr(buf, ' ');
	if (space != NULL) {
		*space = 0;
		{
			auto (pre, pok) = config_parse_key_sequence(buf);
			auto (suf, sok) = config_parse_key_sequence(space + 1);
			if (!pok || !sok) {
				return (0, false);
			}
			if (pre != (TermCTL | (uint32_t)'X')) {
				return (0, false);
			}
			return (TermCTLX | suf, true);
		}
	}

	char *tok = buf;
	while (*tok != 0) {
		const char[..] tv = ranged(tok, strlen(tok) + 1);
		if ((tv[0] == 'M' || tv[0] == 'm') && tv[1] == '-') {
			if ((code & TermMETA) != 0) {
				return (0, false);
			}
			code |= TermMETA;
			tok += 2;
			continue;
		}
		if ((tv[0] == 'C' || tv[0] == 'c') && tv[1] == '-') {
			if ((code & TermCTL) != 0) {
				return (0, false);
			}
			code |= TermCTL;
			tok += 2;
			continue;
		}
		if ((tv[0] == 'S' || tv[0] == 's') && tv[1] == '-') {
			if ((code & TermSHIFT) != 0) {
				return (0, false);
			}
			code |= TermSHIFT;
			tok += 2;
			continue;
		}
		break;
	}

	if (*tok == 0) {
		return (0, false);
	}
	if (strcasecmp(tok, "TAB") == 0) {
		return (code | TermKeyTab, true);
	}
	if (strcasecmp(tok, "ENTER") == 0 || strcasecmp(tok, "RET") == 0) {
		return (code | TermKeyEnter, true);
	}
	if (strcasecmp(tok, "SPACE") == 0 || strcasecmp(tok, "SPC") == 0) {
		return (code | (uint32_t)' ', true);
	}
	if (strcasecmp(tok, "BACKSPACE") == 0 || strcasecmp(tok, "BS") == 0) {
		return (code | (uint32_t)0x7F, true);
	}
	if (strcasecmp(tok, "UP") == 0) {
		return (code | TermKeyUp, true);
	}
	if (strcasecmp(tok, "DOWN") == 0) {
		return (code | TermKeyDown, true);
	}
	if (strcasecmp(tok, "LEFT") == 0) {
		return (code | TermKeyLeft, true);
	}
	if (strcasecmp(tok, "RIGHT") == 0) {
		return (code | TermKeyRight, true);
	}
	if (strcasecmp(tok, "HOME") == 0) {
		return (code | TermKeyHome, true);
	}
	if (strcasecmp(tok, "END") == 0) {
		return (code | TermKeyEnd, true);
	}
	if (strcasecmp(tok, "PAGEUP") == 0 || strcasecmp(tok, "PGUP") == 0) {
		return (code | TermKeyPageUp, true);
	}
	if (strcasecmp(tok, "PAGEDOWN") == 0 || strcasecmp(tok, "PGDOWN") == 0 ||
		strcasecmp(tok, "PGDN") == 0) {
		return (code | TermKeyPageDown, true);
	}
	if (strcasecmp(tok, "DELETE") == 0 || strcasecmp(tok, "DEL") == 0) {
		return (code | TermKeyDelete, true);
	}
	const char[..] last = ranged(tok, strlen(tok) + 1);
	if (last[0] != 0 && last[1] == 0) {
		char b = last[0];
		if ((code & (TermCTL | TermMETA)) != 0 &&
			b >= 'a' && b <= 'z') {
			b = (char)(b - ('a' - 'A'));
		}
		return (code | (uint32_t)b, true);
	}
	return (0, false);
}

static void config_apply_binding(const char *chord, const char *cmd_or_null,
	bool is_null) {
	auto (k, ok) = config_parse_key_sequence(chord);
	if (!ok) {
		display_set_echo("invalid JSON keybinding code");
		return;
	}
	uint32_t code = k;
	if (is_null) {
		runtime_rebind(code, NULL);
		return;
	}
	CommandFn fn = runtime_find_cmd(cmd_or_null);
	if (fn == NULL) {
		display_set_echo("invalid JSON command name");
		return;
	}
	runtime_rebind(code, fn);
}

static void config_apply_var_text(const char *key, const char *text) {
	if (!vars_known(key)) {
		return;
	}
	if (!vars_set_named_text(key, text)) {
		display_set_echo("ignoring invalid config value");
	}
}

static void config_apply_var_value([[region]] Pool* p, const char* key, const JsonValue* value) {
	char numbuf[64] = {
		0
	};

	if (p == NULL || key == NULL || value == NULL) {
		return;
	}
	{
		auto (n, ok) = value.as_i64();
		if (ok && n >= 0 && n <= 4294967295L) {
			snprintf(numbuf, sizeof(numbuf), "%u", (unsigned int)n);
			config_apply_var_text(key, numbuf);
			return;
		}
	}
	if (value.kind() == JsonNumber) {
		display_set_echo("ignoring invalid config value");
		return;
	}
	auto (string_value, sok) = value.as_string();
	if (sok) {
		config_apply_var_text(key, p.cstr(string_value));
	}
}

static void config_apply_keybindings_obj([[region]] Pool* p, const JsonValue* keybindings) {
	if (keybindings == NULL) {
		return;
	}
	if (keybindings.kind() != JsonObject) {
		display_set_echo("invalid JSON keybindings object");
		return;
	}
	for (size_t i = 0; i < keybindings.len(); i++) {
		char chord[ConfigKeyMax] = {
			0
		};
		auto (obj_key, value, ok) = keybindings.entry_at(i);
		if (!ok || value == NULL) {
			continue;
		}
		if (len(obj_key) + 1 > sizeof(chord)) {
			display_set_echo("invalid JSON keybinding code");
			continue;
		}
		memcpy(chord, ptr(obj_key), len(obj_key));
		chord[len(obj_key)] = 0;
		if (value.kind() == JsonNull) {
			config_apply_binding(chord, NULL, true);
			continue;
		}
		if (value.kind() != JsonString) {
			display_set_echo("invalid JSON keybinding value");
			continue;
		}
		auto (cmd, cok) = value.as_string();
		if (!cok) {
			display_set_echo("invalid JSON command name");
			continue;
		}
		config_apply_binding(chord, p.cstr(cmd), false);
	}
}

// config_apply_json applies a jem.json document (variables + keybindings).
bool config_apply_json(char* text, size_t n) {
	if (text == NULL) {
		return false;
	}
	pool p {
		auto (root, err) = json_parse(&p, ranged(text, n));
		if (err.code != JsonOk || root.kind() != JsonObject) {
			return false;
		}
		for (size_t i = 0; i < root.len(); i++) {
			char name[ConfigKeyMax] = {
				0
			};
			auto (obj_key, value, ok) = root.entry_at(i);
			if (!ok || value == NULL) {
				continue;
			}
			if (len(obj_key) + 1 > sizeof(name)) {
				continue;
			}
			memcpy(name, ptr(obj_key), len(obj_key));
			name[len(obj_key)] = 0;
			if (strcmp(name, "keybindings") == 0) {
				config_apply_keybindings_obj(&p, value);
				continue;
			}
			if (strcmp(name, "theme") == 0 && value.kind() == JsonString) {
				auto (theme, tok) = value.as_string();
				if (tok && theme.eq("light")) {
					(void)vars_set_named("theme-mode", 1);
				} else if (tok && theme.eq("dark")) {
					(void)vars_set_named("theme-mode", 0);
				}
				continue;
			}
			config_apply_var_value(&p, name, value);
		}
		return true;
	}
}

// config_load reads ~/.jem.json when present (jem.go ConfigLoad).
void config_load() {
	char path[ConfigPathMax] = {0};
	char[..] data = {0};
	pool p {
		auto (home, ok) = os_home(&p);
		if (!ok || len(home) == 0) {
			return;
		}
		int wn = snprintf(path, sizeof(path), "%.*s/.jem.json",
			(int)len(home), ptr(home));
		if (wn < 0 || (size_t)wn >= sizeof(path)) {
			return;
		}
	}
	FILE *fp = fopen(path, "r");
	if (fp == NULL) {
		return;
	}
	defer fclose(fp);
	defer str_free(&data);
	for (;;) {
		char chunk[4096] = {0};
		size_t got = fread(chunk, 1, sizeof(chunk), fp);
		if (got == 0) {
			break;
		}
		if (len(data) + got + 1 > ConfigFileMax) {
			fprintf(stderr, "jem: %s too large\n", path);
			return;
		}
		if (!str_append(&data, ranged(chunk, got))) {
			return;
		}
	}
	if (ptr(data) == NULL) {
		return;
	}
	if (!str_reserve(&data, len(data) + 1)) {
		return;
	}
	{
		char[..] dv = ranged(ptr(data), len(data) + 1, cap(data));
		dv[len(data)] = 0;
	}
	if (!config_apply_json(ptr(data), len(data))) {
		fprintf(stderr, "jem: invalid %s\n", path);
	}
}
