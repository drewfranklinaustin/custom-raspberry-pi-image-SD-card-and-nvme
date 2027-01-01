/* Test library with no C library dependency. The pointer forces a relocation. */
static int value = 42;
static int *pointer = &value;
int answer(void) { return *(int *volatile *)&pointer == &value ? *pointer : -1; }
