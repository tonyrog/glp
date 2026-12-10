/*
 * glp_fast.h  -  fast term access, bypassing enif_get_* (idea from fnif.h)
 *
 * Only the tag layouts that have been stable for a long time are used
 * (checked against OTP 29 erl_term.h): small integers, flonums, tuples,
 * list cells and atoms.  fast_selftest() verifies the layout at load
 * time against terms built by the real enif API; if anything differs
 * (or the word size is not 64 bits) every accessor falls back to enif.
 */
#ifndef __GLP_FAST_H__
#define __GLP_FAST_H__

#include <stdint.h>
#include "erl_nif.h"

#define FT_PRIMARY_MASK   0x3
#define FT_PRIMARY_HEADER 0x0
#define FT_PRIMARY_LIST   0x1
#define FT_PRIMARY_BOXED  0x2
#define FT_IMMED1_MASK    0xF
#define FT_IMMED1_SMALL   0xF          /* (0x3 << 2) | 0x3 */
#define FT_IMMED1_SIZE    4
#define FT_NIL            0x3B         /* (0x3 << 4) | 0xB */
#define FT_HEADER_MASK    0x3F
#define FT_ARITY_OFFS     6
#define FT_ARITYVAL       0x00         /* tuple header */
#define FT_FLOAT_SUBTAG   (0x6 << 2)
#define FT_HEADER_FLONUM  ((1 << FT_ARITY_OFFS) | FT_FLOAT_SUBTAG)  /* 64-bit */

/* pointers are 8 byte aligned; bit 2 is TAG_LITERAL_PTR where OTP has
   no reserved literal range (64-bit Windows), so mask all three */
#define FT_PTR_MASK     0x7
#define FT_PTR(t)       ((const ERL_NIF_TERM*)((t) & ~(ERL_NIF_TERM)FT_PTR_MASK))
#define FT_IS_BOXED(t)  (((t) & FT_PRIMARY_MASK) == FT_PRIMARY_BOXED)
#define FT_IS_LIST(t)   (((t) & FT_PRIMARY_MASK) == FT_PRIMARY_LIST)
#define FT_IS_SMALL(t)  (((t) & FT_IMMED1_MASK) == FT_IMMED1_SMALL)
#define FT_SMALL(t)     ((intptr_t)(t) >> FT_IMMED1_SIZE)
#define FT_IS_FLOAT(t)  (FT_IS_BOXED(t) && FT_PTR(t)[0] == FT_HEADER_FLONUM)
#define FT_IS_TUPLE(t)  (FT_IS_BOXED(t) && \
			 (FT_PTR(t)[0] & FT_HEADER_MASK) == FT_ARITYVAL)

static int fast_ok = 0;

/* number as double: small, float, (bignum via enif) */
static inline int fast_get_num(ErlNifEnv* env, ERL_NIF_TERM t, double* d)
{
    ErlNifSInt64 i;
    if (fast_ok) {
	if (FT_IS_FLOAT(t)) {
	    union { ERL_NIF_TERM w; double d; } u;
	    u.w = FT_PTR(t)[1];
	    *d = u.d;
	    return 1;
	}
	if (FT_IS_SMALL(t)) { *d = (double) FT_SMALL(t); return 1; }
    }
    if (enif_get_double(env, t, d)) return 1;
    if (enif_get_int64(env, t, &i)) { *d = (double) i; return 1; }
    return 0;
}

static inline int fast_get_float(ErlNifEnv* env, ERL_NIF_TERM t, float* f)
{
    double d;
    if (!fast_get_num(env, t, &d)) return 0;
    *f = (float) d;
    return 1;
}

static inline int fast_get_int64(ErlNifEnv* env, ERL_NIF_TERM t, int64_t* v)
{
    ErlNifSInt64 i;
    if (fast_ok && FT_IS_SMALL(t)) { *v = FT_SMALL(t); return 1; }
    if (!enif_get_int64(env, t, &i)) return 0;
    *v = i;
    return 1;
}

static inline int fast_get_uint64(ErlNifEnv* env, ERL_NIF_TERM t, uint64_t* v)
{
    ErlNifUInt64 u;
    if (fast_ok && FT_IS_SMALL(t)) {
	if (FT_SMALL(t) < 0) return 0;
	*v = (uint64_t) FT_SMALL(t);
	return 1;
    }
    if (!enif_get_uint64(env, t, &u)) return 0;
    *v = u;
    return 1;
}

static inline int fast_get_tuple(ErlNifEnv* env, ERL_NIF_TERM t, int* arity,
				 const ERL_NIF_TERM** elems)
{
    if (fast_ok) {
	if (!FT_IS_TUPLE(t)) return 0;
	*arity = (int)(FT_PTR(t)[0] >> FT_ARITY_OFFS);
	*elems = FT_PTR(t) + 1;
	return 1;
    }
    return enif_get_tuple(env, t, arity, elems);
}

static inline int fast_get_list_cell(ErlNifEnv* env, ERL_NIF_TERM t,
				     ERL_NIF_TERM* h, ERL_NIF_TERM* tl)
{
    if (fast_ok) {
	if (!FT_IS_LIST(t)) return 0;
	*h  = FT_PTR(t)[0];
	*tl = FT_PTR(t)[1];
	return 1;
    }
    return enif_get_list_cell(env, t, h, tl);
}

static inline int fast_is_list(ErlNifEnv* env, ERL_NIF_TERM t)
{
    if (fast_ok) return FT_IS_LIST(t) || t == FT_NIL;
    return enif_is_list(env, t);
}

static inline int fast_is_nil(ErlNifEnv* env, ERL_NIF_TERM t)
{
    if (fast_ok) return t == FT_NIL;
    return enif_is_empty_list(env, t);
}

/* verify the layout against the real API, enable fast access if ok */
static int fast_selftest(ErlNifEnv* env)
{
    static const double ds[] = { 0.0, 1.25, -3.5e300, 1e-300 };
    /* int64: long is 32 bits on Win64 */
    static const ErlNifSInt64 is[] = { 0, 1, -1, 4711, -12345,
                                       ((ErlNifSInt64) 1 << 40),
                                       -((ErlNifSInt64) 1 << 40) };
    ERL_NIF_TERM t, h, tl, l, tup, nil;
    const ERL_NIF_TERM* el;
    unsigned k;
    int ar;

    fast_ok = 0;
    if (sizeof(ERL_NIF_TERM) != 8 || sizeof(double) != 8) return 0;

    for (k = 0; k < sizeof(ds)/sizeof(ds[0]); k++) {
	t = enif_make_double(env, ds[k]);
	if (!FT_IS_FLOAT(t) || FT_IS_SMALL(t) || FT_IS_TUPLE(t)) return 0;
	{
	    union { ERL_NIF_TERM w; double d; } u;
	    u.w = FT_PTR(t)[1];
	    if (u.d != ds[k]) return 0;
	}
    }
    for (k = 0; k < sizeof(is)/sizeof(is[0]); k++) {
	t = enif_make_int64(env, is[k]);
	if (!FT_IS_SMALL(t) || FT_SMALL(t) != is[k] || FT_IS_FLOAT(t)) return 0;
    }
    /* a bignum must not look like a small or a float */
    t = enif_make_uint64(env, UINT64_C(0xffffffffffffffff));
    if (FT_IS_SMALL(t) || FT_IS_FLOAT(t) || FT_IS_TUPLE(t)) return 0;
    /* atoms, binaries, refs must not look like numbers or tuples */
    t = enif_make_atom(env, "glp_selftest");
    if (FT_IS_SMALL(t) || FT_IS_BOXED(t) || FT_IS_LIST(t)) return 0;
    t = enif_make_ref(env);
    if (FT_IS_SMALL(t) || FT_IS_FLOAT(t) || FT_IS_TUPLE(t)) return 0;
    {
	ERL_NIF_TERM bin;
	enif_make_new_binary(env, 100, &bin);
	if (FT_IS_FLOAT(bin) || FT_IS_TUPLE(bin) || FT_IS_SMALL(bin)) return 0;
    }
    nil = enif_make_list(env, 0);
    if (nil != FT_NIL || FT_IS_LIST(nil)) return 0;
    for (ar = 0; ar <= 3; ar++) {
	ERL_NIF_TERM es[3] = { enif_make_int(env, 1), enif_make_double(env, 2.0),
			       nil };
	const ERL_NIF_TERM* el2;
	int ar2;
	tup = enif_make_tuple_from_array(env, es, ar);
	if (!FT_IS_TUPLE(tup) || FT_IS_FLOAT(tup)) return 0;
	if ((int)(FT_PTR(tup)[0] >> FT_ARITY_OFFS) != ar) return 0;
	if (!enif_get_tuple(env, tup, &ar2, &el2) || ar2 != ar) return 0;
	el = FT_PTR(tup) + 1;
	for (k = 0; k < (unsigned) ar; k++)
	    if (el[k] != el2[k]) return 0;
    }
    l = enif_make_list2(env, enif_make_int(env, 7), enif_make_atom(env, "x"));
    if (!FT_IS_LIST(l) || FT_IS_BOXED(l)) return 0;
    if (!enif_get_list_cell(env, l, &h, &tl)) return 0;
    if (FT_PTR(l)[0] != h || FT_PTR(l)[1] != tl) return 0;
    if (FT_IS_TUPLE(l) || FT_IS_FLOAT(l)) return 0;
    {   /* a map is boxed but not a tuple */
	ERL_NIF_TERM m = enif_make_new_map(env);
	if (FT_IS_TUPLE(m) || FT_IS_FLOAT(m)) return 0;
    }
    fast_ok = 1;
    return 1;
}

#endif
