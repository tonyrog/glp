#@BEGIN-C_SRC-DEFAULT-RULES@
ERL=$(shell readlink -f `which erl`)
ERL_TOP=$(ERL:%/bin/erl=%)
OS=$(shell uname -s)
CFLAGS=-MMD -MP -MF .$<.d -I$(ERL_TOP)/usr/include
#@END-C_SRC-DEFAULT-RULES@

# make TARGET=win32: cross compile glp_nif.dll with MinGW-w64, against
# the Windows OTP headers (on Win64 long is 32 bits: the Linux headers
# give a wrong ERL_NIF_TERM), as epx does.  opengl32.dll is loaded with
# LoadLibrary, see glp_wgl.h.
ifeq ($(TARGET), win32)
WIN32_ERL_TOP ?= $(HOME)/.wine/drive_c/Program Files/Erlang OTP
CC = x86_64-w64-mingw32-gcc
CFLAGS = -MMD -MP -MF .$<.win32.d -I"$(WIN32_ERL_TOP)/usr/include"
OBJ = o.win32
NIF = ../priv/glp_nif.dll
LIBS = -lgdi32 -luser32
OBJS = glp_nif.$(OBJ)
else
OBJ = o
NIF = ../priv/glp_nif.so
endif

# macOS: OpenGL.framework is loaded with dlopen (as libGL), CGL and
# Cocoa are linked (glp_macos.m, the views and windows of the main
# thread).  A bundle, the VM's symbols are found when it is loaded.
ifeq ($(OS), Darwin)
ifneq ($(TARGET), win32)
MACOS = 1
endif
endif

# libGL and libX11 are loaded with dlopen, only headers are needed here.
# GL headers from include/ (the ones the generated files are made from,
# see gen_src/README.md), X11 from the system
CFLAGS+=-Iinclude
CFLAGS+=-std=gnu99 -Wall -Wextra -Wno-unused-parameter -O2 -fPIC
LDFLAGS+=-shared
ifdef MACOS
CFLAGS += -DGL_SILENCE_DEPRECATION
LDFLAGS = -bundle -undefined dynamic_lookup
LIBS = -framework Cocoa -framework OpenGL
OBJS = glp_nif.o glp_macos.o
else ifneq ($(TARGET), win32)
LIBS = -ldl -lpthread
OBJS = glp_nif.o glp_native.o
endif

all: $(NIF)

glp_nif.$(OBJ): glp_native.h glp_wgl.h glp_cgl.h glp_macos.h glp_ops.h glp_ops_gl.h glp_gl_funcs.h glp_pname.h glp_pget_gl.h glp_enc.i glp_fast.h

$(NIF): $(OBJS)
	$(CC) $(LDFLAGS) $(OBJS) $(LIBS) -o $@

%.o:	%.c
	$(CC) $(CFLAGS) -c $<

%.o:	%.m
	$(CC) $(CFLAGS) -fno-objc-arc -Wno-deprecated-declarations -c $<

%.o.win32: %.c
	$(CC) $(CFLAGS) -c $< -o $@

clean:
	rm -f *.o *.o.win32 ../priv/glp_nif.so ../priv/glp_nif.dll .*.d

.%.d:	;

-include .*.d
