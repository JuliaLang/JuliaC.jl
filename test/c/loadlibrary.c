#include <windows.h>
#include <stdio.h>

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    HMODULE lib = LoadLibraryA(argv[1]);
    if (!lib) {
        fprintf(stderr, "LoadLibrary failed: %lu\n", GetLastError());
        return 3;
    }
    int (*add_one)(int) = (int (*)(int))GetProcAddress(lib, "jc_add_one");
    if (!add_one || add_one(41) != 42) return 4;
    return 0;
}
