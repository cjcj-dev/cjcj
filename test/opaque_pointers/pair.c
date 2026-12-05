#include <stdint.h>

struct Pair {
    int64_t left;
    int64_t right;
};

int64_t pairValue(struct Pair pair)
{
    return pair.left * 10 + pair.right;
}
