# Not part of the normal build: needs the EGL and wayland-egl headers.
#   make -C test/wlgl        build
#   make -C test/wlgl run    run (in a Wayland session)
ERL_ROOT := $(shell erl -noshell -eval 'io:format("~s",[code:root_dir()]),halt().')
EPX_EBIN ?= ../../../epx/ebin

all: wlgl_nif.so wlgl.beam

wlgl_nif.so: wlgl_nif.c
	$(CC) -O2 -fPIC -shared -Wall -I$(ERL_ROOT)/usr/include -o $@ $< \
	  -lEGL -lGL -lwayland-egl -lwayland-client

wlgl.beam: wlgl.erl
	erlc $<

run: all
	erl -noshell -pa $(EPX_EBIN) -pa . -eval 'wlgl:test().'

clean:
	rm -f wlgl_nif.so wlgl.beam

.PHONY: all run clean
