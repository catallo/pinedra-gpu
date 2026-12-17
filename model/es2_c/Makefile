# The ES2 profile's model in C (mfgpu2.h), for the ES2 driver's PC build and its checks: make -C model/es2_c
# build/libmfgpu2.so for tests/test_es2_c.py and MODEL=c, build/libmfgpu2.a for the driver, build/replay for
# recorded command rings. -ffp-contract=off: the arithmetic of the Python model.
CFLAGS ?= -O2 -g
override CFLAGS += -std=gnu11 -Wall -Wextra -fPIC -ffp-contract=off -I$(B)
B ?= build
PY = ../pinedra

all: $(B)/libmfgpu2.so $(B)/libmfgpu2.a $(B)/replay $(B)/units.so

# the tables the model computes in Python: reciprocals, the scalar unit's, the level of detail's correction
$(B)/tables.h: gen_tables.py $(PY)/recip.py $(PY)/es2/scalar.py $(PY)/es2/texture.py
	mkdir -p $(B)
	python3 gen_tables.py $@

$(B)/mfgpu2.o: mfgpu2.c mfgpu2.h $(B)/tables.h
	$(CC) $(CFLAGS) -c mfgpu2.c -o $@

$(B)/libmfgpu2.so: $(B)/mfgpu2.o
	$(CC) $(CFLAGS) -shared $< -o $@ -lm

$(B)/libmfgpu2.a: $(B)/mfgpu2.o
	ar rcs $@ $<

$(B)/replay: replay.c $(B)/mfgpu2.o
	$(CC) $(CFLAGS) $^ -o $@ -lm

# the model's inner functions, for tests/test_es2_c.py
$(B)/units.so: ../../tests/es2_c_units.c mfgpu2.c $(B)/tables.h
	$(CC) $(CFLAGS) -I. -shared $< -o $@ -lm

clean:
	rm -rf $(B)
