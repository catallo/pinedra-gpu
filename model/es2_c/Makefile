# The ES2 profile's model in C (pnd_es2.h), for the ES2 driver's PC build and its checks: make -C model/es2_c
# build/libpnd_es2.so for tests/test_es2_c.py and MODEL=c, build/libpnd_es2.a for the driver, build/replay for
# recorded command rings. -ffp-contract=off: the arithmetic of the Python model.
CFLAGS ?= -O2 -g
override CFLAGS += -std=gnu11 -Wall -Wextra -fPIC -ffp-contract=off -I$(B)
B ?= build
PY = ../pinedra

all: $(B)/libpnd_es2.so $(B)/libpnd_es2.a $(B)/replay $(B)/units.so

# the tables the model computes in Python: reciprocals, the scalar unit's, the level of detail's correction
$(B)/tables.h: gen_tables.py $(PY)/recip.py $(PY)/es2/scalar.py $(PY)/es2/texture.py
	mkdir -p $(B)
	python3 gen_tables.py $@

$(B)/pnd_es2.o: pnd_es2.c pnd_es2.h $(B)/tables.h
	$(CC) $(CFLAGS) -c pnd_es2.c -o $@

$(B)/libpnd_es2.so: $(B)/pnd_es2.o
	$(CC) $(CFLAGS) -shared $< -o $@ -lm

$(B)/libpnd_es2.a: $(B)/pnd_es2.o
	ar rcs $@ $<

$(B)/replay: replay.c $(B)/pnd_es2.o
	$(CC) $(CFLAGS) $^ -o $@ -lm

# the model's inner functions, for tests/test_es2_c.py
$(B)/units.so: ../../tests/es2_c_units.c pnd_es2.c $(B)/tables.h
	$(CC) $(CFLAGS) -I. -shared $< -o $@ -lm

clean:
	rm -rf $(B)
