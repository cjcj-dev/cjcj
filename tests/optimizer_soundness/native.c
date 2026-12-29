// Execute the lit loops and heap escape with an aliased writer, a protected
// page and an actual mutator. The fault handler observes the preceding store.
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

extern long alias_bound(long *, long *, long);
extern long store_before_bound(void *, volatile long *, long);
extern long *aggregate_escape(void *);
static volatile long marker;

void throw_oob(void) { _Exit(0); }

void *test_new_object(void *ti, int size) { return calloc(1, size); }
struct Field { long *p; };
void mutate(struct Field arg) { *arg.p = 42; }
void mutate_int(uintptr_t bits) { ((long *)bits)[1] = 42; }
typedef long vector2 __attribute__((vector_size(16)));
void mutate_vec(vector2 v) { ((long *)v[0])[1] = 42; }

static void fault(int sig) { _Exit(marker == 1 ? 0 : 1); }

int main(int argc, char **argv) {
    long len = 2;
    switch (argv[1][0]) {
    case 'a':
        alias_bound(&len, &len, 2);
        return 1; // The second iteration must throw.
    case 'h': {
        long *obj = aggregate_escape(NULL);
        int dirty = obj[1] != 0;
        free(obj);
        return dirty;
    }
    case 's': {
        void *page = mmap(NULL, sysconf(_SC_PAGESIZE), PROT_NONE,
                          MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (page == MAP_FAILED || signal(SIGSEGV, fault) == SIG_ERR)
            return 2;
        store_before_bound(page, &marker, 1);
        return 1;
    }
    }
    return 2;
}
