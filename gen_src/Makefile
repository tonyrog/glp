#@BEGIN-APP-DEFAULT-RULES@
APP=$(shell basename `cd ..; pwd`)
ERLC="$(shell which erlc)"
ERLC_FLAGS=-MMD -MP -MF .$<.d -I ../.. +debug_info
YRL_SRC=$(wildcard *.yrl)
XRL_SRC=$(wildcard *.xrl)
ERL_SOURCES=$(wildcard *.erl) $(YRL_SRC:%.yrl=%.erl) $(XRL_SRC:%.xrl=%.erl)
ERL_OBJECTS=$(ERL_SOURCES:%.erl=../ebin/%.beam)
ALL_OBJECTS=$(ERL_OBJECTS)
ERL_MODULES=$(ERL_SOURCES:%.erl=%)
comma=,
empty=
space = $(empty) $(empty)
MODULES=$(subst $(space),$(comma),$(ERL_MODULES))
VERSION=$(shell git describe --always --tags)
APP_SRC=$(APP).app.src
APP_TARGET=../ebin/$(APP).app

.PRECIOUS: $(YRL_SRC:%.yrl=%.erl) $(XRL_SRC:%.xrl=%.erl)

all: $(APP_TARGET) $(ALL_OBJECTS)

clean:
	rm -f $(ALL_OBJECTS) *.core .*.d $(APP_TARGET)

../ebin/%.beam: %.erl
	$(ERLC) $(ERLC_FLAGS) -o ../ebin $<

%.erl: %.yrl
	$(ERLC) $<

%.erl: %.xrl
	$(ERLC) $<

.%.d: ;

-include .*.d
#@END-APP-DEFAULT-RULES@

# glp prototype: Erlang API from the C op table
glp: ../ebin/glp_gen.beam
	erl -noshell -pa ../ebin -run glp_gen main ../c_src/glp_ops.h ../src/glp_api.hrl ../c_src/glp_enc.i

# The GL API from the GL headers, see README.md:
#   make -C gen_src xml    c_src/include/GL/*.h -> gl_xml/ (doxygen)
#   make -C gen_src gl     gl_xml/ + glapi.conf -> c_src/glp_ops_gl.h,
#                          glp_gl_funcs.h, glp_pget_gl.h, include/gl.hrl
# The results are checked in, a normal build needs neither step.
GL_HEADERS = $(wildcard ../c_src/include/GL/*.h)
GL_XML = gl_xml/gl_8h.xml gl_xml/glext_8h.xml gl_xml/glu_8h.xml

xml: $(GL_XML)

$(GL_XML): $(GL_HEADERS) gl_doxygen.conf
	doxygen gl_doxygen.conf > doxygen.log 2>&1 || (tail doxygen.log; false)

gl: $(GL_XML) ../ebin/glp_gen_gl.beam ../ebin/glp_gl_gen.beam
	erl -noshell -pa ../ebin -run glp_gen_gl main

.PHONY: xml gl
