// Writes the counters of an instrumented image to a new file in JULIAC_PGO_DIR at exit, in
// LLVM's raw profile format. This replaces compiler-rt's profile runtime, which has to match
// the version of LLVM and has no JLL for most of them.
//
// The format is defined in compiler-rt/include/profile/InstrProfData.inc

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#ifdef _WIN32
#include <io.h>
#else
#include <unistd.h>
#define O_BINARY 0
#endif

#ifdef _WIN32
// The linker sorts the parts of a section by what follows the `$`, and LLVM uses `$M`
#define SECTION_BOUNDS(name, section_name) \
    __attribute__((section(section_name "$A"), aligned(16), used)) static char name##_before[16]; \
    __attribute__((section(section_name "$Z"), aligned(16), used)) static char name##_end[16];
SECTION_BOUNDS(data, ".lprfd")
SECTION_BOUNDS(counters, ".lprfc")
SECTION_BOUNDS(names, ".lprfn")
#define data_start (data_before + sizeof(data_before))
#define counters_start (counters_before + sizeof(counters_before))
#define names_start (names_before + sizeof(names_before))
#define HIDDEN
#else
#ifdef __APPLE__
#define SECTION_START(name) __asm__("section$start$__DATA$__llvm_prf_" name)
#define SECTION_END(name) __asm__("section$end$__DATA$__llvm_prf_" name)
#else
#define SECTION_START(name) __asm__("__start___llvm_prf_" name)
#define SECTION_END(name) __asm__("__stop___llvm_prf_" name)
#endif
#define HIDDEN __attribute__((visibility("hidden")))

extern HIDDEN const char data_start[] SECTION_START("data"), data_end[] SECTION_END("data");
extern HIDDEN const char counters_start[] SECTION_START("cnts"), counters_end[] SECTION_END("cnts");
extern HIDDEN const char names_start[] SECTION_START("names"), names_end[] SECTION_END("names");
#endif

// Defined by the instrumented code. The low bits are the version, the rest are flags.
extern HIDDEN const uint64_t __llvm_profile_raw_version;

// Instrumented code refers to this to link the runtime
HIDDEN int __llvm_profile_runtime;

static void write_profile(FILE *f)
{
    uint32_t version = (uint32_t)__llvm_profile_raw_version;
    uint64_t record_size = version >= 11 ? 72 : 64;
    uint64_t records = (data_end - data_start) / record_size;
    uint64_t names_size = names_end - names_start;
    uint64_t header[20];
    int n = 0;
    header[n++] = 0xff6c70726f667281; // "\xfflprofr\x81"
    header[n++] = __llvm_profile_raw_version;
    header[n++] = 0; // size of the binary ids
    header[n++] = records;
    header[n++] = 0; // padding before the counters
    header[n++] = (counters_end - counters_start) / sizeof(uint64_t);
    header[n++] = 0; // padding after the counters
    header[n++] = 0; // size of the bitmap
    header[n++] = 0; // padding after the bitmap
    if (version >= 11) {
        header[n++] = 0; // number of uniform counters
        header[n++] = 0; // padding after the uniform counters
        header[n++] = 0; // offset of the uniform counters
    }
    header[n++] = names_size;
    uintptr_t counters_delta = (uintptr_t)counters_start - (uintptr_t)data_start;
#ifdef _WIN32
    counters_delta = (uint32_t)counters_delta; // the relative offsets in the data have 32 bits
#endif
    header[n++] = counters_delta;
    header[n++] = 0; // offset of the bitmap
    header[n++] = (uintptr_t)names_start;
    if (version >= 10) {
        header[n++] = 0; // number of vtables
        header[n++] = 0; // size of the vtable names
    }
    header[n++] = version >= 10 ? 2 : 1; // last kind of value profile

    static const char padding[8];
    fwrite(header, sizeof(uint64_t), n, f);
    fwrite(data_start, record_size, records, f);
    fwrite(counters_start, 1, counters_end - counters_start, f);
    fwrite(names_start, 1, names_size, f);
    fwrite(padding, 1, -names_size % 8, f);
}

__attribute__((destructor)) static void write_profile_at_exit(void)
{
    char path[sizeof(JULIAC_PGO_DIR) + 16];
    int fd, i = 0;
    do {
        snprintf(path, sizeof(path), "%s/%d", JULIAC_PGO_DIR, i++);
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_BINARY, 0600);
    } while (fd == -1 && errno == EEXIST);
    FILE *f = fd == -1 ? NULL : fdopen(fd, "wb");
    if (f == NULL) {
        perror("juliac: could not write the profile to " JULIAC_PGO_DIR);
        return;
    }
    write_profile(f);
    if (fclose(f) != 0)
        perror("juliac: could not write the profile to " JULIAC_PGO_DIR);
}
