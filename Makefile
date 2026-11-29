# oi — Odin + quickjs-ng agent harness
#
#   make            build ./oi (CLI + daemon modes)
#   make lib        build libharness.so (C-ABI embedding)
#   make test       run Odin unit tests + end-to-end tests
#   make clean

ODIN    ?= odin
CC      ?= cc
BUILD   := build
CFLAGS  := -O2 -fPIC -D_GNU_SOURCE -w

QJS_DIR := third_party/quickjs-ng
QJS_SRC := $(QJS_DIR)/quickjs.c $(QJS_DIR)/libregexp.c $(QJS_DIR)/libunicode.c $(QJS_DIR)/dtoa.c
QJS_OBJ := $(patsubst $(QJS_DIR)/%.c,$(BUILD)/qjs/%.o,$(QJS_SRC))

SQL_DIR := third_party/sqlite
SQL_DEF := -DSQLITE_THREADSAFE=2 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_DQS=0

ODIN_SRC := $(shell find src -name '*.odin') $(shell find src -name '*.js')
ODIN_FLAGS ?= -o:speed

.PHONY: all deps lib test clean

all: oi

$(BUILD)/qjs/%.o: $(QJS_DIR)/%.c
	@mkdir -p $(dir $@)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/libqjs.a: $(QJS_OBJ)
	ar rcs $@ $^

$(BUILD)/sqlite3.o: $(SQL_DIR)/sqlite3.c
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) $(SQL_DEF) -c $< -o $@

$(BUILD)/libsqlite3.a: $(BUILD)/sqlite3.o
	ar rcs $@ $^

deps: $(BUILD)/libqjs.a $(BUILD)/libsqlite3.a

oi: deps $(ODIN_SRC)
	$(ODIN) build src/cmd/oi -out:oi $(ODIN_FLAGS)

lib: deps $(ODIN_SRC)
	$(ODIN) build src/cmd/libharness -build-mode:shared -out:$(BUILD)/libharness.so $(ODIN_FLAGS)

test: oi lib
	$(ODIN) test src/harness -define:ODIN_TEST_TRACK_MEMORY=false
	./tests/e2e.sh

clean:
	rm -rf $(BUILD) oi
