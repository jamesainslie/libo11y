/* helper.c is built without debug info, so the dSYM names nodebug_helper
   only in its symbol table. See generate.sh. */
__attribute__((noinline)) int nodebug_helper(int v) {
	return v * 5 + 1;
}
