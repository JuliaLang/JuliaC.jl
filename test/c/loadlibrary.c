#include <windows.h>
#include <stdio.h>

int main(int argc, char **argv)
{
    /* Julia's loader can terminate the process before returning to this host. */
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    if (argc != 2) return 2;
    printf("LOAD_BEGIN %s\n", argv[1]);
    HMODULE lib = LoadLibraryA(argv[1]);
    if (!lib) {
        fprintf(stderr, "LoadLibrary failed: %lu\n", GetLastError());
        return 3;
    }
    printf("LOAD_OK\n");
    int (*add_one)(int) = (int (*)(int))GetProcAddress(lib, "jc_add_one");
    if (!add_one) {
        fprintf(stderr, "GetProcAddress failed: %lu\n", GetLastError());
        return 4;
    }
    printf("CALL_BEGIN jc_add_one\n");
    int result = add_one(41);
    printf("CALL_RESULT %d\n", result);
    if (result != 42) return 4;
    printf("HOST_OK\n");
    return 0;
}
