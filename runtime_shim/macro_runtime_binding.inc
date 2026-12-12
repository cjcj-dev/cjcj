// Check the producer's search path before loading a Linux macro or running
// its constructors. The supported Linux hosts use native ELF64 DSOs.
#include <ctype.h>
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int SameDirectory(const char *path, const char *runtime)
{
    char real[PATH_MAX];
    return realpath(*path ? path : ".", real) && strcmp(real, runtime) == 0;
}

static int HasRuntime(const char *dir)
{
    char file[PATH_MAX];
    int len = snprintf(file, sizeof(file), "%s/libcangjie-runtime.so", *dir ? dir : ".");
    return len < 0 || (size_t)len >= sizeof(file) || access(file, F_OK) == 0;
}

// Empty search path entries name the working directory. The first runtime
// found on LD_LIBRARY_PATH must be the selected SDK's.
static int CheckLibraryPath(const char *runtime)
{
    const char *entry = getenv("LD_LIBRARY_PATH");
    if (!entry || !*entry) return -1;
    for (;;) {
        char path[PATH_MAX];
        size_t len = strcspn(entry, ":;");
        if (len >= sizeof(path) || memchr(entry, '$', len)) return -1;
        memcpy(path, entry, len);
        path[len] = 0;
        if (HasRuntime(path)) return SameDirectory(path, runtime) ? 0 : -1;
        if (!entry[len]) return -1;
        entry += len + 1;
    }
}

static int CheckRPath(char *entry, const char *origin, const char *runtime)
{
    for (int first = 1;; first = 0) {
        char *next = strchr(entry, ':');
        if (next) *next++ = 0;
        char path[PATH_MAX];
        const char *suffix = NULL;
        if (strncmp(entry, "${ORIGIN}", 9) == 0) {
            suffix = entry + 9;
        } else if (strncmp(entry, "$ORIGIN", 7) == 0 &&
                   !isalnum((unsigned char)entry[7]) && entry[7] != '_') {
            suffix = entry + 7;
        }
        if (suffix) {
            int len = snprintf(path, sizeof(path), "%s%s", origin, suffix);
            if (len < 0 || (size_t)len >= sizeof(path)) return -1;
            entry = path;
        }
        if (first && SameDirectory(entry, runtime)) return 0;
        // A relocated standalone stdx can fall back to LD_LIBRARY_PATH only
        // when its original ORIGIN-relative paths supply no runtime.
        if ((first && !suffix) || strchr(entry, '$') || HasRuntime(entry)) return -1;
        if (!next) return CheckLibraryPath(runtime);
        entry = next;
    }
}

static int ReadAt(int fd, uint64_t offset, void *out, size_t size)
{
    if (offset > INT64_MAX || size > SSIZE_MAX) return 0;
    ssize_t count;
    do {
        count = pread(fd, out, size, (off_t)offset);
    } while (count < 0 && errno == EINTR);
    return count == (ssize_t)size;
}

static int ReadMacroRPath(int fd, const char *origin, const char *runtime)
{
    Elf64_Ehdr header;
    struct stat file;
    if (fstat(fd, &file) || !S_ISREG(file.st_mode) || !ReadAt(fd, 0, &header, sizeof(header)) ||
        memcmp(header.e_ident, ELFMAG, SELFMAG) || header.e_ident[EI_CLASS] != ELFCLASS64 ||
        header.e_ident[EI_DATA] != ELFDATA2LSB || header.e_type != ET_DYN ||
        header.e_phentsize != sizeof(Elf64_Phdr) || !header.e_phnum) return -1;

    const uint64_t length = (uint64_t)file.st_size;
    const size_t bytes = header.e_phnum * sizeof(Elf64_Phdr);
    if (header.e_phoff > length || bytes > length - header.e_phoff) return -1;
    Elf64_Phdr *segments = (Elf64_Phdr *)malloc(bytes);
    if (!segments) return -1;
    int result = -1;
    const Elf64_Phdr *dynamic = NULL;
    uint64_t strings = 0, size = 0, offset = UINT64_MAX;
    int terminated = 0;
    if (!ReadAt(fd, header.e_phoff, segments, bytes)) goto done;
    for (size_t i = 0; i < header.e_phnum; ++i) {
        const Elf64_Phdr *segment = &segments[i];
        if (segment->p_offset > length || segment->p_filesz > length - segment->p_offset) goto done;
        if (segment->p_type == PT_DYNAMIC) {
            if (dynamic) goto done;
            dynamic = segment;
        }
    }
    if (!dynamic) goto done;
    for (uint64_t i = 0; i < dynamic->p_filesz / sizeof(Elf64_Dyn); ++i) {
        Elf64_Dyn entry;
        if (!ReadAt(fd, dynamic->p_offset + i * sizeof(entry), &entry, sizeof(entry))) goto done;
        if (entry.d_tag == DT_NULL) { terminated = 1; break; }
        // RUNPATH does not propagate to dependencies in the macro namespace.
        if (entry.d_tag == DT_RUNPATH) goto done;
        if (entry.d_tag == DT_STRTAB) strings = entry.d_un.d_ptr;
        if (entry.d_tag == DT_STRSZ) size = entry.d_un.d_val;
        if (entry.d_tag == DT_RPATH) {
            if (offset != UINT64_MAX) goto done;
            offset = entry.d_un.d_val;
        }
    }
    if (!terminated || !strings || offset >= size) goto done;
    // Map the virtual DT_STRTAB address through the file-backed PT_LOAD.
    for (size_t i = 0; i < header.e_phnum; ++i) {
        const Elf64_Phdr *segment = &segments[i];
        if (segment->p_type != PT_LOAD || strings < segment->p_vaddr) continue;
        uint64_t delta = strings - segment->p_vaddr;
        if (delta >= segment->p_filesz) continue;
        if (size > segment->p_filesz - delta) goto done;
        char *path = (char *)malloc(size - offset);
        if (!path) goto done;
        if (ReadAt(fd, segment->p_offset + delta + offset, path, size - offset) &&
            memchr(path, 0, size - offset)) {
            result = CheckRPath(path, origin, runtime);
        }
        free(path);
        break;
    }
done:
    free(segments);
    return result;
}

#ifdef __cplusplus
extern "C"
#endif
int CJSelfhostCheckMacroRuntimeBinding(const char *image, const char *runtimeDirectory)
{
    char realImage[PATH_MAX], runtime[PATH_MAX];
    if (!image || !runtimeDirectory || !realpath(image, realImage) ||
        !realpath(runtimeDirectory, runtime)) return -1;
    char *name = strrchr(realImage, '/');
    if (!name) return -1;
    int fd = open(realImage, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return -1;
    const char *origin = name == realImage ? "/" : realImage;
    *name++ = 0;
    int standard = !strcmp(origin, runtime) && !strncmp(name, "libcangjie-std-", 15);
    int result = standard ? 0 : ReadMacroRPath(fd, origin, runtime);
    close(fd);
    return result;
}
