EPX_EBIN ?= ../../../epx/ebin
WX_INC = $(shell erl -noshell -eval 'io:format("~s", [code:lib_dir(wx)]), halt().')/include

all: wlsub.beam

wlsub.beam: wlsub.erl
	erlc -I $(WX_INC) $<

run: all
	erl -noshell -pa ../../ebin -pa $(EPX_EBIN) -pa . -run wlsub run

clean:
	rm -f wlsub.beam

.PHONY: all run clean
