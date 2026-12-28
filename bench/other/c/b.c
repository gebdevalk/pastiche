/* The inputs are read through a volatile, so nothing is worked out at compile time. */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static int64_t hidden(int64_t x) { volatile int64_t v = x; return v; }
static int64_t fib(int64_t n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
static int64_t gcd(int64_t a, int64_t b) { while (b) { int64_t t = a % b; a = b; b = t; } return a; }
static int64_t mandel(double cr, double ci, int64_t max) {
    double x = 0, y = 0; int64_t n = 0;
    for (; n < max && x * x + y * y < 4; n++) { double t = x * x - y * y + cr; y = 2 * x * y + ci; x = t; }
    return n;
}
struct P { int64_t x, y; };
/* C has no hash map of its own: a small one with open addressing, grown at half full. */
struct Map { int64_t *k, *v; char *used; size_t cap, len; };
static size_t slot(const struct Map *m, int64_t k) {
    size_t i = ((uint64_t)k * 0x9E3779B97F4A7C15ull >> 32) & (m->cap - 1);
    while (m->used[i] && m->k[i] != k) i = (i + 1) & (m->cap - 1);
    return i;
}
static struct Map map_new(size_t cap) {
    struct Map m = { malloc(cap * 8), malloc(cap * 8), calloc(cap, 1), cap, 0 };
    return m;
}
static void put(struct Map *m, int64_t k, int64_t v) {
    if (m->len * 2 >= m->cap) {
        struct Map n = map_new(m->cap * 2);
        for (size_t i = 0; i < m->cap; i++) if (m->used[i]) { size_t j = slot(&n, m->k[i]); n.used[j] = 1; n.k[j] = m->k[i]; n.v[j] = m->v[i]; }
        n.len = m->len; free(m->k); free(m->v); free(m->used); *m = n;
    }
    size_t i = slot(m, k);
    if (!m->used[i]) { m->used[i] = 1; m->k[i] = k; m->len++; }
    m->v[i] = v;
}
static void run(const char *k) {
    if (!strcmp(k, "fib")) printf("%lld\n", (long long)fib(hidden(32)));
    else if (!strcmp(k, "collatz")) {
        int64_t best = 0, lim = hidden(1000000);
        for (int64_t i = 1; i < lim; i++) {
            int64_t n = i, c = 0;
            while (n != 1) { n = n % 2 == 0 ? n / 2 : n * 3 + 1; c++; }
            if (c > best) best = c;
        }
        printf("%lld\n", (long long)best);
    } else if (!strcmp(k, "mandel")) {
        int64_t s = hidden(300), t = 0; double fs = s;
        for (int64_t j = 0; j < s; j++) for (int64_t i = 0; i < s; i++) t += mandel(i * 2.5 / fs - 2.0, j * 2.5 / fs - 1.25, 100);
        printf("%lld\n", (long long)t);
    } else if (!strcmp(k, "loop")) {
        int64_t q = 0, n = hidden(10000000);
        for (int64_t i = 0; i < n; i++) q = (q + 3) * 7 % 1000003;
        printf("%lld\n", (long long)q);
    } else if (!strcmp(k, "float")) {
        double x = 0; int64_t n = hidden(3000000);
        for (int64_t i = 0; i < n; i++) x = (x + 1.5) * 0.999;
        printf("%.13f\n", x);
    } else if (!strcmp(k, "chain")) {
        double t = 0; int64_t n = hidden(100000);
        for (int r = 0; r < 100; r++) { double s = 0; for (int64_t x = 0; x < n; x++) { double y = x * 0.5; s += y * y; } t += s; }
        printf("%.1f\n", t);
    } else if (!strcmp(k, "array")) {
        int64_t r = 0;
        for (int q = 0; q < 11; q++) { int64_t n = hidden(100000); r = 0; for (int64_t x = 0; x < n; x++) if (x * 2 % 3 == 0) r += x * 2; }
        printf("%lld\n", (long long)r);
    } else if (!strcmp(k, "sieve")) {
        int64_t n = hidden(5000000), c = 0;
        uint8_t *b = calloc(n, 1);
        for (int64_t i = 2; i < n; i++) if (!b[i]) { c++; for (int64_t j = i * i; j < n; j += i) b[j] = 1; }
        printf("%lld\n", (long long)c); free(b);
    } else if (!strcmp(k, "struct")) {
        int64_t s = 0, n = hidden(2000000);
        for (int64_t i = 0; i < n; i++) { const struct P p = { i, 2 }; s += p.x + p.y; }
        printf("%lld\n", (long long)s);
    } else if (!strcmp(k, "ratio")) {
        int64_t num = 0, den = 1, lim = hidden(1000000);
        for (int64_t i = 1; i < lim; i++) {
            int64_t q = i % 10 + 1, nn = num * q + den, nd = den * q, g = gcd(nn, nd);
            num = nn / g; den = nd / g;
        }
        printf("%lld/%lld\n", (long long)num, (long long)den);
    } else if (!strcmp(k, "map")) {
        struct Map m = map_new(8); int64_t n = hidden(500000), s = 0;
        for (int64_t i = 0; i < n; i++) put(&m, i % 1000, i);
        for (int64_t i = 0; i < n; i++) s += m.v[slot(&m, i % 1000)];
        printf("%lld\n", (long long)s); free(m.k); free(m.v); free(m.used);
    } else if (!strcmp(k, "text")) {
        size_t s = 0; int64_t n = hidden(500000);
        for (int64_t i = 0; i < n; i++) {
            int len = snprintf(NULL, 0, "item %lld x", (long long)i);
            char *t = malloc(len + 1);
            snprintf(t, len + 1, "item %lld x", (long long)i);
            s += strlen(t); free(t);
        }
        printf("%zu\n", s);
    }
}
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }
int main(int argc, char **argv) {
    if (argc < 3) { run(argv[1]); return 0; }
    /* warm: the work again and again in one process, the best is shown */
    double best = 1e18, spent = 0;
    for (int r = 0; r < 20 && (r < 3 || spent < 25000); r++) {
        double t = now(); run(argv[1]); double d = now() - t;
        if (d < best) best = d;
        spent += d;
    }
    printf("BEST %.4f\n", best);
}
