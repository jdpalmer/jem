/* state_test — bookmarks / recent prune + toggle (isolated via JEM_STATE_FILE). */
import "runtime";
import "os";
import "str";

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void check(bool v) {
	if (!v) {
		abort();
	}
}

int main() {
	char path[4096] = {0};
	char state_path[4096] = {0};
	snprintf(path, sizeof(path), "/tmp/jem-state-test-%d.txt", getpid());
	snprintf(state_path, sizeof(state_path), "/tmp/jem-state-%d.json", getpid());
	check(os_set_env("JEM_STATE_FILE", ranged(state_path, strlen(state_path))));

	{
		FILE *fp = fopen(path, "w");
		check(fp != NULL);
		fputs("hello\n", fp);
		fclose(fp);
	}

	/* Reset tables via load of empty/missing state file. */
	(void)unlink(state_path);
	state_load();
	check(state_bookmark_count() == 0);
	check(state_recent_count() == 0);

	{
		auto (added, ok) = state_bookmark_toggle(ranged(path, strlen(path)));
		check(ok);
		check(added);
	}
	check(state_path_bookmarked(ranged(path, strlen(path))));
	check(state_bookmark_count() == 1);

	{
		auto (added2, ok2) = state_bookmark_toggle(ranged(path, strlen(path)));
		check(ok2);
		check(!added2);
	}
	check(!state_path_bookmarked(ranged(path, strlen(path))));

	{
		auto (added3, ok3) = state_bookmark_toggle(ranged(path, strlen(path)));
		check(ok3 && added3);
	}
	state_recent_push(ranged(path, strlen(path)));
	check(state_recent_count() == 1);

	check(unlink(path) == 0);
	(void)state_prune();
	check(state_bookmark_count() == 0);
	check(state_recent_count() == 0);

	(void)unlink(state_path);
	return 0;
}
