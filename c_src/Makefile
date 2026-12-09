#@BEGIN-C_SRC-DEFAULT-RULES@
ERL=$(shell readlink -f `which erl`)
ERL_TOP=$(ERL:%/bin/erl=%)
OS=$(shell uname -s)
CFLAGS=-MMD -MP -MF .$<.d -I$(ERL_TOP)/usr/include
#@END-C_SRC-DEFAULT-RULES@

# libGL and libX11 are loaded with dlopen, only headers are needed here.
# GL headers from include/ (the ones the generated files are made from,
# see gen_src/README.md), X11 from the system
CFLAGS+=-Iinclude
CFLAGS+=-std=gnu99 -Wall -Wextra -Wno-unused-parameter -O2 -fPIC
LDFLAGS+=-shared
LIBS = -ldl -lpthread

OBJS = glp_nif.o glp_native.o

all: ../priv/glp_nif.so

glp_nif.o: glp_native.h glp_ops.h glp_ops_gl.h glp_gl_funcs.h glp_pname.h glp_pget_gl.h glp_enc.i glp_fast.h

../priv/glp_nif.so: $(OBJS)
	$(CC) $(LDFLAGS) $(OBJS) $(LIBS) -o $@

%.o:	%.c
	$(CC) $(CFLAGS) -c $<

clean:
	rm -f $(OBJS) ../priv/glp_nif.so .*.d

.%.d:	;

-include .*.d
