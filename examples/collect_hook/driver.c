#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#define load(p) LoadLibraryA(p)
#define symbol(h, n) GetProcAddress(h, n)
#else
#include <dlfcn.h>
#define load(p) dlopen(p, RTLD_NOW | RTLD_GLOBAL)
#define symbol(h, n) dlsym(h, n)
#endif

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    void *h = load(argv[1]);
    if (!h) return 3;
    const char *names[] = {"square_code", "cube_code"};
    for (int i = 0; i < 2; ++i) {
        const char *(*code)(void) = (const char *(*)(void))symbol(h, names[i]);
        if (!code || !strlen(code())) return 4;
        printf("%s:\n%s\n", names[i], code());
    }
    return 0;
}
