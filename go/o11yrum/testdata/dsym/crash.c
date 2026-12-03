/* crash.c is the program behind the dSYM fixture. See generate.sh. */
static volatile int sink;

/* scale is always inlined into crash_now, so the DWARF holds a
   DW_TAG_inlined_subroutine for it. */
static inline __attribute__((always_inline)) void scale(int *p, int v) {
	sink = v;
	*p = v * 3;
}

__attribute__((noinline)) void crash_now(int *p, int v) {
	sink = v + 7;
	scale(p, v + 1);
	sink = v + 2;
}

/* nodebug_helper is in helper.c, built without debug info, so only the
   symbol table names it. */
extern int nodebug_helper(int);

int main(int argc, char **argv) {
	(void)argv;
	int *p = argc > 5 ? &argc : (int *)0;
	crash_now(p, nodebug_helper(argc));
	return 0;
}
