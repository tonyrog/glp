# Search 3D Life for gliders, oscillators and still lifes (see life3search.c)
#   make run          100000 soups per rule, ~10 min on 4 cores
#   make diag         soups symmetric around the (1,1,1) diagonal

all: life3search

life3search: life3search.c
	$(CC) -O2 -fopenmp -o $@ $<

run: life3search
	./life3search 45 5 100000 7 zoo_4555.txt
	./life3search 567 6 100000 7 zoo_5766.txt

diag: life3search
	./life3search 45 5 100000 11 diag_4555.txt diag
	./life3search 567 6 100000 11 diag_5766.txt diag

# SAT: a glider of period P moving (DX,DY,DZ) in an N^3 box, as CNF
# (one neighbour counter per cell) for varp or any DIMACS solver
N ?= 4
P ?= 4
DX ?= -1
DY ?= 0
DZ ?= 1
RULE ?= 4 5 5
SOLVER ?= varp sat bj

sat:
	python3 -I life3cnf.py $(N) $(P) $(DX) $(DY) $(DZ) $(RULE) glider.cnf
	$(SOLVER) glider.cnf

# the same in varp's own language (big: the counts become sorting circuits)
varp:
	varp sat bj life3_eq.varp n=$(N) p=$(P) dx=$(DX) dy=$(DY) dz=$(DZ) lo=4 hi=5 b=5

clean:
	rm -f life3search zoo_*.txt diag_*.txt glider.cnf glider.cnf.map

.PHONY: all run diag sat varp clean
