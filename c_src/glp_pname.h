/* pname driven getters (glGetIntegerv, glGetTexParameterfv, ...)
 *
 * How many values a getter writes depends on its pname. The table gives
 * the count for the pnames that write more than one value, or the pname
 * that holds the count for those that write a list (the count is then
 * asked for with the same getter and the same other arguments, as
 * glGetIntegerv(GL_NUM_COMPRESSED_TEXTURE_FORMATS) before
 * glGetIntegerv(GL_COMPRESSED_TEXTURE_FORMATS)).
 *
 * A pname not in the table (most of them write one value, others come
 * from extensions) is asked twice into a PN_DETECT element buffer filled
 * with two different byte patterns: an element is written if it differs
 * from the fill in either call, which gives the exact count.
 *
 * Replies: one value -> the value, a fixed count -> a tuple, a list
 * pname -> a list, nothing written (bad pname, GL error set) -> undefined.
 */

#define PN_DETECT 64     /* buffer elements: more than any fixed count */

enum {
    PF_STATE,            /* glGet{Boolean,Integer,Integer64,Float,Double}[i_]v */
    PF_TEX,              /* glGetTex[ture]Parameter*, glGetSamplerParameter* */
    PF_LIGHT,
    PF_MATERIAL,
    PF_TEXENV,
    PF_TEXGEN,
    PF_VATTRIB,          /* glGetVertexAttrib* */
    PF_PROGRAM,          /* glGetProgramiv */
    PF_UBLOCK,           /* glGetActiveUniformBlockiv */
    PF_ATOMIC,           /* glGetActiveAtomicCounterBufferiv */
    PF_COLORTABLE,
    PF_CONVOLUTION,
    PF_OTHER             /* no table: always detected */
};

typedef struct {
    uint8_t fam;
    GLenum  pname;
    int     count;       /* > 0 fixed count, 0 = list, see count_pname */
    GLenum  count_pname;
} pname_ent_t;

#define PN(f, p, n)   { PF_##f, GL_##p, n, 0 },
#define PNL(f, p, cp) { PF_##f, GL_##p, 0, GL_##cp },

static const pname_ent_t pname_tab[] = {
    /* glGet*v state */
    PN(STATE, DEPTH_RANGE, 2)
    PN(STATE, LINE_WIDTH_RANGE, 2)
    PN(STATE, ALIASED_LINE_WIDTH_RANGE, 2)
    PN(STATE, POINT_SIZE_RANGE, 2)
    PN(STATE, ALIASED_POINT_SIZE_RANGE, 2)
    PN(STATE, MAX_VIEWPORT_DIMS, 2)
    PN(STATE, POLYGON_MODE, 2)
    PN(STATE, VIEWPORT_BOUNDS_RANGE, 2)
    PN(STATE, MAP1_GRID_DOMAIN, 2)
    PN(STATE, MAP2_GRID_SEGMENTS, 2)
    PN(STATE, DEPTH_BOUNDS_EXT, 2)
    PN(STATE, CURRENT_NORMAL, 3)
    PN(STATE, VIEWPORT, 4)
    PN(STATE, SCISSOR_BOX, 4)
    PN(STATE, COLOR_CLEAR_VALUE, 4)
    PN(STATE, COLOR_WRITEMASK, 4)
    PN(STATE, BLEND_COLOR, 4)
    PN(STATE, CURRENT_COLOR, 4)
    PN(STATE, CURRENT_SECONDARY_COLOR, 4)
    PN(STATE, CURRENT_TEXTURE_COORDS, 4)
    PN(STATE, CURRENT_RASTER_POSITION, 4)
    PN(STATE, CURRENT_RASTER_COLOR, 4)
    PN(STATE, CURRENT_RASTER_SECONDARY_COLOR, 4)
    PN(STATE, CURRENT_RASTER_TEXTURE_COORDS, 4)
    PN(STATE, FOG_COLOR, 4)
    PN(STATE, LIGHT_MODEL_AMBIENT, 4)
    PN(STATE, ACCUM_CLEAR_VALUE, 4)
    PN(STATE, MAP2_GRID_DOMAIN, 4)
    PN(STATE, MODELVIEW_MATRIX, 16)
    PN(STATE, PROJECTION_MATRIX, 16)
    PN(STATE, TEXTURE_MATRIX, 16)
    PN(STATE, COLOR_MATRIX, 16)
    PN(STATE, TRANSPOSE_MODELVIEW_MATRIX, 16)
    PN(STATE, TRANSPOSE_PROJECTION_MATRIX, 16)
    PN(STATE, TRANSPOSE_TEXTURE_MATRIX, 16)
    PN(STATE, TRANSPOSE_COLOR_MATRIX, 16)
    PNL(STATE, COMPRESSED_TEXTURE_FORMATS, NUM_COMPRESSED_TEXTURE_FORMATS)
    PNL(STATE, PROGRAM_BINARY_FORMATS, NUM_PROGRAM_BINARY_FORMATS)
    PNL(STATE, SHADER_BINARY_FORMATS, NUM_SHADER_BINARY_FORMATS)
    /* texture and sampler parameters */
    PN(TEX, TEXTURE_BORDER_COLOR, 4)
    PN(TEX, TEXTURE_SWIZZLE_RGBA, 4)
    /* fixed function */
    PN(LIGHT, AMBIENT, 4)
    PN(LIGHT, DIFFUSE, 4)
    PN(LIGHT, SPECULAR, 4)
    PN(LIGHT, POSITION, 4)
    PN(LIGHT, SPOT_DIRECTION, 3)
    PN(MATERIAL, AMBIENT, 4)
    PN(MATERIAL, DIFFUSE, 4)
    PN(MATERIAL, SPECULAR, 4)
    PN(MATERIAL, EMISSION, 4)
    PN(MATERIAL, COLOR_INDEXES, 3)
    PN(TEXENV, TEXTURE_ENV_COLOR, 4)
    PN(TEXGEN, OBJECT_PLANE, 4)
    PN(TEXGEN, EYE_PLANE, 4)
    PN(VATTRIB, CURRENT_VERTEX_ATTRIB, 4)
    PN(COLORTABLE, COLOR_TABLE_SCALE, 4)
    PN(COLORTABLE, COLOR_TABLE_BIAS, 4)
    PN(CONVOLUTION, CONVOLUTION_BORDER_COLOR, 4)
    PN(CONVOLUTION, CONVOLUTION_FILTER_SCALE, 4)
    PN(CONVOLUTION, CONVOLUTION_FILTER_BIAS, 4)
    /* programs */
    PN(PROGRAM, COMPUTE_WORK_GROUP_SIZE, 3)
    PNL(UBLOCK, UNIFORM_BLOCK_ACTIVE_UNIFORM_INDICES, UNIFORM_BLOCK_ACTIVE_UNIFORMS)
    PNL(ATOMIC, ATOMIC_COUNTER_BUFFER_ACTIVE_ATOMIC_COUNTER_INDICES,
	ATOMIC_COUNTER_BUFFER_ACTIVE_ATOMIC_COUNTERS)
};

#undef PN
#undef PNL

/* calls the getter with its other arguments taken from the op slots */
typedef void (*pget_fn)(const slot_t* a, GLenum pname, void* buf);

/* > 0 fixed count, 0 list (count in *cp), -1 not in the table */
static int pname_lookup(int fam, GLenum pname, GLenum* cp)
{
    size_t i;
    for (i = 0; i < sizeof(pname_tab)/sizeof(pname_tab[0]); i++) {
	if (pname_tab[i].fam == fam && pname_tab[i].pname == pname) {
	    *cp = pname_tab[i].count_pname;
	    return pname_tab[i].count;
	}
    }
    return -1;
}

static size_t kind_size(char kind)
{
    switch (kind) {
    case 'd': case 'q': case 'Q': return 8;
    case 'b': return sizeof(GLboolean);
    default:  return 4;
    }
}

static ERL_NIF_TERM pname_reply(ErlNifEnv* E, const void* buf, size_t n,
				char kind)
{
    if (n == 0) return ATOM(undefined);
    if (n == 1) return mk_num(E, buf, 0, kind);
    return mk_nums(E, buf, n, kind, 1);
}

static ERL_NIF_TERM pname_get(ErlNifEnv* E, pget_fn get, const slot_t* a,
			      int fam, GLenum pname, char kind)
{
    size_t es = kind_size(kind);
    GLenum cp = 0;
    int n = (fam == PF_OTHER) ? -1 : pname_lookup(fam, pname, &cp);

    if (n > 0) {                              /* fixed count */
	uint64_t buf[PN_DETECT];
	memset(buf, 0, sizeof(buf));
	get(a, pname, buf);
	return pname_reply(E, buf, (size_t) n, kind);
    }
    if (n == 0) {                             /* list, count first */
	uint64_t cbuf[PN_DETECT];
	double cnt;
	size_t m;
	void* buf;
	ERL_NIF_TERM res;
	memset(cbuf, 0, sizeof(cbuf));
	get(a, cp, cbuf);
	switch (kind) {
	case 'f': { GLfloat v; memcpy(&v, cbuf, sizeof(v)); cnt = v; break; }
	case 'd': { GLdouble v; memcpy(&v, cbuf, sizeof(v)); cnt = v; break; }
	case 'q': case 'Q': { int64_t v; memcpy(&v, cbuf, sizeof(v)); cnt = (double) v; break; }
	default:  { GLint v; memcpy(&v, cbuf, sizeof(v)); cnt = v; break; }
	}
	m = (cnt > 0) ? (size_t) cnt : 0;
	/* some slack: a driver that writes one more does no harm */
	buf = glp_tmp((m + 4) * es);
	if (m > 0) get(a, pname, buf);
	res = mk_nums(E, buf, m, kind, 0);
	enif_free(buf);
	return res;
    }
    else {                                    /* detect */
	uint64_t b1[PN_DETECT], b2[PN_DETECT];
	const uint8_t* p1 = (const uint8_t*) b1;
	const uint8_t* p2 = (const uint8_t*) b2;
	size_t i, j, m = 0;
	memset(b1, 0xA5, sizeof(b1));
	memset(b2, 0x5A, sizeof(b2));
	get(a, pname, b1);
	get(a, pname, b2);
	for (i = 0; i < PN_DETECT; i++) {
	    for (j = 0; j < es; j++) {
		if (p1[i*es+j] != 0xA5 || p2[i*es+j] != 0x5A) {
		    m = i + 1;
		    break;
		}
	    }
	}
	return pname_reply(E, b1, m, kind);
    }
}
