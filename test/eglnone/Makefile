# Not part of the normal build: needs the EGL headers.
#   make -C test/eglnone        build
#   make -C test/eglnone run    run without DISPLAY/WAYLAND_DISPLAY
ERL_ROOT := $(shell erl -noshell -eval 'io:format("~s",[code:root_dir()]),halt().')
EPX_EBIN ?= ../../../epx/ebin

all: eglnone_nif.so eglnone.beam

eglnone_nif.so: eglnone_nif.c
	$(CC) -O2 -fPIC -shared -Wall -I$(ERL_ROOT)/usr/include -o $@ $< -lEGL -lGL

eglnone.beam: eglnone.erl
	erlc $<

run: all
	env -u DISPLAY -u WAYLAND_DISPLAY erl -noshell -pa $(EPX_EBIN) -pa . -run eglnone test .

clean:
	rm -f eglnone_nif.so eglnone.beam eglnone.png

.PHONY: all run clean
