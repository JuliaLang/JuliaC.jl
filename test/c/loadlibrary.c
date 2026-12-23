#include <windows.h>
#include <stdio.h>
#include <tlhelp32.h>
#include <string.h>

int main(int argc, char **argv)
{
    /* Julia's loader can terminate the process before returning to this host. */
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    if (argc < 2 || argc > 3) return 2;
    int (*add_one[2])(int);
    int (*regex_check[2])(int);
    for (int i = 0; i < argc - 1; i++) {
        printf("LOAD_BEGIN %s\n", argv[i + 1]);
        HMODULE lib = LoadLibraryA(argv[i + 1]);
        if (!lib) {
            fprintf(stderr, "LoadLibrary failed: %lu\n", GetLastError());
            return 3;
        }
        printf("LOAD_OK\n");
        add_one[i] = (int (*)(int))GetProcAddress(lib, "jc_add_one");
        regex_check[i] = (int (*)(int))GetProcAddress(lib, "jc_regex_check");
        if (!add_one[i] || !regex_check[i]) {
            fprintf(stderr, "GetProcAddress failed: %lu\n", GetLastError());
            return 4;
        }
        printf("CALL_BEGIN jc_add_one\n");
        int result = add_one[i](41);
        printf("CALL_RESULT %d\n", result);
        if (result != 42) return 4;
        printf("REGEX_BEGIN\n");
        result = regex_check[i](42);
        printf("REGEX_RESULT %d\n", result);
        if (result != 1) return 4;
    }
    /* A second runtime must not disturb the first runtime's cached library handles. */
    for (int i = 0; i < argc - 1; i++) {
        if (add_one[i](41) != 42 || regex_check[i](43) != 1) return 4;
    }
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, 0);
    if (snapshot == INVALID_HANDLE_VALUE) return 5;
    MODULEENTRY32 entry;
    entry.dwSize = sizeof(entry);
    if (Module32First(snapshot, &entry)) {
        do {
            if (_strnicmp(entry.szModule, "libpcre2", 8) == 0)
                printf("PCRE_DLL=%s\n", entry.szExePath);
        } while (Module32Next(snapshot, &entry));
    }
    CloseHandle(snapshot);
    printf("HOST_OK\n");
    return 0;
}
