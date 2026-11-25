# payment-adapter（C23）构建
#   make            编译 ./payment-adapter
# GCC C23 支持：https://gcc.gnu.org/projects/c-status.html
CC      ?= gcc
CFLAGS  ?= -std=c23 -O2 -g -Wall -Wextra -Wpedantic -fno-omit-frame-pointer -D_GNU_SOURCE -I/usr/include/postgresql
LDLIBS  := -lmicrohttpd -lpq -lrabbitmq -ljansson -lcrypto -lcurl -lpthread
SRCS    := src/main.c src/relay.c src/otel.c

payment-adapter: $(SRCS) src/common.h src/otel.h
	$(CC) $(CFLAGS) -o $@ $(SRCS) $(LDLIBS)

clean:
	rm -f payment-adapter
.PHONY: clean
