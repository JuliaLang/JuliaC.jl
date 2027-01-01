#include <stdio.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif

typedef int (*reopen_fn)(void);

#ifdef _WIN32
int wmain(int argc, wchar_t **argv) {
#else
int main(int argc, char **argv) {
#endif
    if (argc < 2) {
        fprintf(stderr, "usage: ctest_loaded_libs <library>\n");
        return 2;
    }
#ifdef _WIN32
    HMODULE h = LoadLibraryW(argv[1]);
    if (!h) { fprintf(stderr, "LoadLibrary failed: %lu\n", (unsigned long)GetLastError()); return 1; }
    reopen_fn reopen = (reopen_fn)GetProcAddress(h, "jc_reopen_libz");
#else
    void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!h) { fprintf(stderr, "dlopen failed: %s\n", dlerror()); return 1; }
    reopen_fn reopen = (reopen_fn)dlsym(h, "jc_reopen_libz");
#endif
    if (!reopen) { fprintf(stderr, "jc_reopen_libz not found\n"); return 1; }
    printf("reopen=%d\n", reopen());
    return 0;
}
