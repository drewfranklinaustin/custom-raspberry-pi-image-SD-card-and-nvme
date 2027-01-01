/* Android-target library that imports one function from the loader. */
void host_print(const char *text);
int answer(void) { host_print("hello from an Android library"); return 42; }
