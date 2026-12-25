/* Search 3D Life (totalistic, 26 neighbours) for gliders, oscillators
 * and still lifes: random soups in a box; the isolated small objects
 * left are taken out, run alone and checked for periodicity.
 *
 *   life3search S B soups seed out.txt [diag]
 *
 * diag: every soup looks the same after (x,y,z) -> (y,z,x), a third of
 * a turn around the diagonal (1,1,1).  The rule keeps that symmetry, so
 * an object on the diagonal that has it can only move along it.
 *   e.g.  life3search 45 5 20000 1 zoo_4555.txt     (S4-5 / B5)
 *         life3search 567 6 20000 1 zoo_5766.txt    (S5-7 / B6)
 *
 * Output, one line per kind of object (the same up to rotation,
 * reflection and phase counts once), as Erlang terms:
 *   {Kind, Period, {DX,DY,DZ}, NCells, Found, [{X,Y,Z},...]}.
 * Kind = glider | oscillator | still.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <omp.h>

#define N      64              /* soup box */
#define SOUP   12              /* random part, in the middle */
#define GENS   240
#define MAXC   80              /* object size at most */
#define MAXP   12              /* period at most */

static uint32_t S_mask, B_mask;
static int diag;

typedef struct { int8_t x, y, z; } cell_t;

/* n^3 cells; box = x0,y0,z0,x1,y1,z1: no live cell outside (x0 > x1: none) */
typedef struct { int n; uint8_t* c; int box[6]; } grid_t;

static inline int idx(int n, int x, int y, int z) { return (z * n + y) * n + x; }

static void grid_new(grid_t* g, int n)
{
    g->n = n; g->c = calloc((size_t)n * n * n, 1);
    g->box[0] = g->box[1] = g->box[2] = n; g->box[3] = g->box[4] = g->box[5] = -1;
}

static void grid_free(grid_t* g) { free(g->c); }

static inline void box_add(int* b, int x, int y, int z)
{
    if (x < b[0]) b[0] = x; if (y < b[1]) b[1] = y; if (z < b[2]) b[2] = z;
    if (x > b[3]) b[3] = x; if (y > b[4]) b[4] = y; if (z > b[5]) b[5] = z;
}

static void set(grid_t* g, int x, int y, int z) { g->c[idx(g->n, x, y, z)] = 1; box_add(g->box, x, y, z); }

/* b := next generation of a (only a's box grown by one is looked at) */
static void step(const grid_t* a, grid_t* b)
{
    int n = a->n;
    for (int z = b->box[2]; z <= b->box[5]; z++)
        for (int y = b->box[1]; y <= b->box[4]; y++)
            memset(b->c + idx(n, b->box[0], y, z), 0, b->box[3] - b->box[0] + 1);
    int nb[6] = {n, n, n, -1, -1, -1};
    if (a->box[0] <= a->box[3]) {
        int r[6];
        for (int i = 0; i < 3; i++) {
            r[i] = a->box[i] > 0 ? a->box[i] - 1 : 0;
            r[i + 3] = a->box[i + 3] < n - 1 ? a->box[i + 3] + 1 : n - 1;
        }
        for (int z = r[2]; z <= r[5]; z++)
            for (int y = r[1]; y <= r[4]; y++)
                for (int x = r[0]; x <= r[3]; x++) {
                    int c = 0;
                    for (int dz = -1; dz <= 1; dz++) {
                        int zz = z + dz; if (zz < 0 || zz >= n) continue;
                        for (int dy = -1; dy <= 1; dy++) {
                            int yy = y + dy; if (yy < 0 || yy >= n) continue;
                            const uint8_t* row = a->c + idx(n, 0, yy, zz);
                            for (int dx = -1; dx <= 1; dx++) {
                                int xx = x + dx; if (xx < 0 || xx >= n) continue;
                                c += row[xx];
                            }
                        }
                    }
                    uint8_t s = a->c[idx(n, x, y, z)];
                    c -= s;
                    if (s ? (S_mask >> c) & 1 : (B_mask >> c) & 1) {
                        b->c[idx(n, x, y, z)] = 1;
                        box_add(nb, x, y, z);
                    }
                }
    }
    memcpy(b->box, nb, sizeof(nb));
}

static int cells_of(const grid_t* g, cell_t* out, int max)
{
    int k = 0;
    for (int z = g->box[2]; z <= g->box[5]; z++)
        for (int y = g->box[1]; y <= g->box[4]; y++)
            for (int x = g->box[0]; x <= g->box[3]; x++)
                if (g->c[idx(g->n, x, y, z)]) {
                    if (k < max) { out[k].x = x; out[k].y = y; out[k].z = z; }
                    k++;
                }
    return k;
}

static int cmp_cell(const void* a, const void* b)
{
    const cell_t* p = a; const cell_t* q = b;
    if (p->z != q->z) return p->z - q->z;
    if (p->y != q->y) return p->y - q->y;
    return p->x - q->x;
}

/* moved so that the minimum is 0, and sorted */
static void normalise(cell_t* c, int k)
{
    int mx = 127, my = 127, mz = 127;
    for (int i = 0; i < k; i++) {
        if (c[i].x < mx) mx = c[i].x; if (c[i].y < my) my = c[i].y; if (c[i].z < mz) mz = c[i].z;
    }
    for (int i = 0; i < k; i++) { c[i].x -= mx; c[i].y -= my; c[i].z -= mz; }
    qsort(c, k, sizeof(cell_t), cmp_cell);
}

/* the least of the 48 rotations and reflections */
static void canonical(const cell_t* c, int k, cell_t* best)
{
    static const int perm[6][3] = {{0,1,2},{0,2,1},{1,0,2},{1,2,0},{2,0,1},{2,1,0}};
    cell_t t[MAXC];
    for (int p = 0; p < 6; p++)
        for (int s = 0; s < 8; s++) {
            for (int i = 0; i < k; i++) {
                int v[3] = {c[i].x, c[i].y, c[i].z}, w[3];
                for (int a = 0; a < 3; a++) {
                    w[a] = v[perm[p][a]];
                    if (s & (1 << a)) w[a] = -w[a];
                }
                t[i].x = w[0]; t[i].y = w[1]; t[i].z = w[2];
            }
            normalise(t, k);
            if ((p == 0 && s == 0) || memcmp(t, best, k * sizeof(cell_t)) < 0)
                memcpy(best, t, k * sizeof(cell_t));
        }
}

typedef struct {
    int kind;                  /* 0 still, 1 oscillator, 2 glider */
    int period, dx, dy, dz, k, found;
    cell_t key[MAXC];          /* canonical, least over the phases */
    cell_t shape[MAXC];        /* one phase, as found */
} obj_t;

static obj_t zoo[8192];
static int nzoo;

/* run one object alone: back to itself (maybe moved) within MAXP? */
static int analyse(cell_t* c, int k, obj_t* o)
{
    normalise(c, k);
    int ext = 0;
    for (int i = 0; i < k; i++) {
        if (c[i].x > ext) ext = c[i].x; if (c[i].y > ext) ext = c[i].y; if (c[i].z > ext) ext = c[i].z;
    }
    int off = MAXP + 3, n = ext + 1 + 2 * off;
    grid_t a, b;
    grid_new(&a, n); grid_new(&b, n);
    for (int i = 0; i < k; i++) set(&a, c[i].x + off, c[i].y + off, c[i].z + off);
    int b0[6]; memcpy(b0, a.box, sizeof(b0));
    cell_t cur[MAXC], key[MAXC], best[MAXC];
    canonical(c, k, best);
    int ok = 0;
    for (int p = 1; p <= MAXP && !ok; p++) {
        step(&a, &b);
        grid_t t = a; a = b; b = t;
        if (a.box[0] > a.box[3]) break;                       /* died */
        if (a.box[0] < 1 || a.box[1] < 1 || a.box[2] < 1 ||
            a.box[3] > n - 2 || a.box[4] > n - 2 || a.box[5] > n - 2) break;   /* grows */
        int kk = cells_of(&a, cur, MAXC);
        if (kk > MAXC) break;
        normalise(cur, kk);
        if (kk == k) {
            canonical(cur, kk, key);
            if (memcmp(key, best, k * sizeof(cell_t)) < 0) memcpy(best, key, k * sizeof(cell_t));
            if (memcmp(cur, c, k * sizeof(cell_t)) == 0) {
                o->period = p;
                o->dx = a.box[0] - b0[0]; o->dy = a.box[1] - b0[1]; o->dz = a.box[2] - b0[2];
                o->kind = (o->dx || o->dy || o->dz) ? 2 : (p == 1 ? 0 : 1);
                o->k = k;
                memcpy(o->key, best, k * sizeof(cell_t));
                memcpy(o->shape, c, k * sizeof(cell_t));
                ok = 1;
            }
        }
    }
    grid_free(&a); grid_free(&b);
    return ok;
}

static void record(obj_t* o)
{
    #pragma omp critical
    {
        int i;
        for (i = 0; i < nzoo; i++)
            if (zoo[i].k == o->k && zoo[i].period == o->period &&
                memcmp(zoo[i].key, o->key, o->k * sizeof(cell_t)) == 0) { zoo[i].found++; break; }
        if (i == nzoo && nzoo < 8192) {
            o->found = 1; zoo[nzoo++] = *o;
            if (o->kind == 2)
                fprintf(stderr, "GLIDER%s %d cells, period %d, moves (%d,%d,%d)\n",
                        (o->dx && o->dy && o->dz) ? " (3D diagonal)" : "", o->k, o->period, o->dx, o->dy, o->dz);
        }
    }
}

/* the objects of a soup: cells within distance 3 of each other belong
   together (so an object is at least 3 empty cells from the others) */
static void harvest(const grid_t* g, int* label, int* stack)
{
    memset(label, 0, sizeof(int) * N * N * N);
    int nl = 0;
    for (int z0 = g->box[2]; z0 <= g->box[5]; z0++)
    for (int y0 = g->box[1]; y0 <= g->box[4]; y0++)
    for (int x0 = g->box[0]; x0 <= g->box[3]; x0++) {
        int i0 = idx(N, x0, y0, z0);
        if (!g->c[i0] || label[i0]) continue;
        nl++;
        int sp = 0, k = 0, bad = 0;
        cell_t c[MAXC];
        stack[sp++] = i0; label[i0] = nl;
        while (sp) {
            int i = stack[--sp];
            int x = i % N, y = (i / N) % N, z = i / (N * N);
            if (x < 3 || y < 3 || z < 3 || x > N - 4 || y > N - 4 || z > N - 4) bad = 1;
            if (k < MAXC) { c[k].x = x; c[k].y = y; c[k].z = z; } else bad = 1;
            k++;
            for (int dz = -3; dz <= 3; dz++) for (int dy = -3; dy <= 3; dy++) for (int dx = -3; dx <= 3; dx++) {
                int xx = x + dx, yy = y + dy, zz = z + dz;
                if (xx < 0 || yy < 0 || zz < 0 || xx >= N || yy >= N || zz >= N) continue;
                int j = idx(N, xx, yy, zz);
                if (g->c[j] && !label[j]) { label[j] = nl; stack[sp++] = j; }
            }
        }
        if (!bad) {
            obj_t o; memset(&o, 0, sizeof(o));
            if (analyse(c, k, &o)) record(&o);
        }
    }
}

int main(int argc, char** argv)
{
    if (argc < 6) { fprintf(stderr, "usage: %s S B soups seed out\n", argv[0]); return 1; }
    for (char* p = argv[1]; *p; p++) S_mask |= 1u << (*p - '0');
    for (char* p = argv[2]; *p; p++) B_mask |= 1u << (*p - '0');
    int soups = atoi(argv[3]);
    unsigned seed0 = atoi(argv[4]);
    diag = argc > 6 && strcmp(argv[6], "diag") == 0;
    int done = 0;
    #pragma omp parallel
    {
        int* label = malloc(sizeof(int) * N * N * N);
        int* stack = malloc(sizeof(int) * N * N * N);
        grid_t a, b;
        grid_new(&a, N); grid_new(&b, N);
        #pragma omp for schedule(dynamic, 8)
        for (int s = 0; s < soups; s++) {
            memset(a.c, 0, N * N * N); memset(b.c, 0, N * N * N);
            a.box[0] = a.box[1] = a.box[2] = N; a.box[3] = a.box[4] = a.box[5] = -1;
            memcpy(b.box, a.box, sizeof(a.box));
            unsigned r = seed0 * 2654435761u + (unsigned)s * 40503u + 1;
            double dens = 0.15 + 0.25 * ((s * 7919) % 100) / 100.0;   /* 15..40 % */
            int o = (N - SOUP) / 2;
            for (int z = 0; z < SOUP; z++) for (int y = 0; y < SOUP; y++) for (int x = 0; x < SOUP; x++) {
                r = r * 1103515245u + 12345u;
                if (((r >> 8) & 0xffff) < dens * (diag ? 0.4 : 1.0) * 65536) {
                    set(&a, x + o, y + o, z + o);
                    if (diag) { set(&a, y + o, z + o, x + o); set(&a, z + o, x + o, y + o); }
                }
            }
            for (int g = 1; g <= GENS; g++) {
                step(&a, &b);
                grid_t t = a; a = b; b = t;
                if (a.box[0] > a.box[3]) break;
                if (g == GENS / 2 || g == GENS) harvest(&a, label, stack);
            }
            #pragma omp atomic
            done++;
            if (done % 1000 == 0) fprintf(stderr, "%d soups, %d kinds\n", done, nzoo);
        }
        grid_free(&a); grid_free(&b); free(label); free(stack);
    }
    FILE* f = fopen(argv[5], "w");
    static const char* kinds[] = {"still", "oscillator", "glider"};
    for (int pass = 2; pass >= 0; pass--)
        for (int i = 0; i < nzoo; i++) {
            obj_t* o = &zoo[i];
            if (o->kind != pass) continue;
            fprintf(f, "{%s, %d, {%d,%d,%d}, %d, %d, [", kinds[o->kind], o->period,
                    o->dx, o->dy, o->dz, o->k, o->found);
            for (int j = 0; j < o->k; j++)
                fprintf(f, "%s{%d,%d,%d}", j ? "," : "", o->shape[j].x, o->shape[j].y, o->shape[j].z);
            fprintf(f, "]}.\n");
        }
    fclose(f);
    int n[3] = {0, 0, 0};
    for (int i = 0; i < nzoo; i++) n[zoo[i].kind]++;
    fprintf(stderr, "done: %d still, %d oscillator, %d glider kinds\n", n[0], n[1], n[2]);
    return 0;
}
