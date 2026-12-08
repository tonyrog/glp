# gen_src: generated parts of glp

Everything generated is checked in: a normal build (`make` at the top)
needs only erl and a C compiler, not the tools here. Run them after a
change to one of their inputs, and check in the inputs and the results
together.

## The GL API

```
c_src/include/GL/*.h  --doxygen-->  gen_src/gl_xml/*.xml  --glp_gen_gl-->  c_src/glp_ops_gl.h
c_src/include/KHR/*.h  (gl_doxygen.conf)  (not in git)      (+ glapi.conf)  c_src/glp_gl_funcs.h
                                                                            c_src/glp_pget_gl.h
                                                                            include/gl.hrl
                                                                            gen_src/glp_gen_gl.skipped
```

```
make -C gen_src xml gl
```

- `c_src/include/` holds the GL headers (Mesa `gl.h`, Khronos `glext.h`,
  SGI `glu.h`, Khronos `khrplatform.h`, licenses in the files). The
  generator reads them and the NIF is compiled against them, so both see
  the same types and constants on every machine. To move to a newer GL,
  replace `glext.h` (https://registry.khronos.org/OpenGL/api/GL/glext.h)
  and regenerate.
- `glapi.conf`: functions to skip and argument annotations (lengths,
  output arguments, tuple sizes).
- `glp_gl_gen.erl`, `glp_gl_gen_erl.erl`, `glp_gen_util.erl`,
  `glp_gl_gen.hrl`: the front end (header parser, `gl.hrl` writer) of Dan
  Gudmundsson's gl generator in OTP's `lib/wx/api_gen` (`gl_gen.erl`,
  `gl_gen_erl.erl`, `gen_util.erl`, `gl_gen.hrl`), as is `glapi.conf`.
  Renamed with a `glp_` prefix so they do not clash with the wx modules on
  the same code path; its wx back ends are not used.
- `glp_gen_gl.erl`: the glp back end. Ops written by hand in
  `c_src/glp_ops.h` take precedence over generated ones with the same name;
  functions with no glp form are listed in `glp_gen_gl.skipped`.
- `c_src/glp_pname.h` (hand written): how many values the pname getters
  return. Add a pname there, no regeneration needed.

Needs doxygen (tested with 1.15) for `xml`, and erl for `gl`.

## The op table

```
c_src/glp_ops.h (+ glp_ops_gl.h)  --glp_gen-->  src/glp_api.hrl, c_src/glp_enc.i
```

`glp_gen.erl` runs as part of the normal build (only erl is needed), its
results are not checked in.

## Adding or changing an op

- A hand written op: add an `OP(...)` line to `c_src/glp_ops.h`, see the
  comment at the top for the signature characters. Same name as a
  generated op replaces it.
- A different mapping for a whole class of functions: change
  `glp_gen_gl.erl` (or an annotation in `glapi.conf`), run
  `make -C gen_src gl` and check in the result.
- Never edit the generated files, the next run overwrites them.
