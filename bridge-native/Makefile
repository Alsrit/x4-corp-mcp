CC      ?= gcc
LUAI    ?= /usr/include/luajit-2.1
CFLAGS  ?= -Wall -Wextra -O2
LDFLAGS ?= -shared -fPIC

TARGET  := x4bridge.so
SRC     := x4bridge.c

.PHONY: all test clean deploy

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(LDFLAGS) $(CFLAGS) -I$(LUAI) -o $@ $<
	@# Intentionally no -lluajit-5.1: lua_* must resolve from the host.

test: $(TARGET)
	luajit test_luajit.lua

deploy: $(TARGET)
	cp -f $(TARGET) ../x4-mod/x4corp/$(TARGET)

clean:
	rm -f $(TARGET) ../x4-mod/x4corp/$(TARGET)
