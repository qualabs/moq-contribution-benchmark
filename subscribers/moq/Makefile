BINARY  := moq-receiver
SOURCES := receiver.c session_flow.c track_table.c catalog.c media_sink.c \
           sei.c metrics.c dump.c log.c

# libmoq's picoquic adapter headers include picoquic's own headers, which
# picoquic does not install; point this at the source tree libmoq was built
# against.
MOQ_PICOQUIC_SOURCE_DIR ?= $(HOME)/libmoq/.deps/picoquic-ci/picoquic
MOQ_PICOTLS_PREFIX      ?= $(HOME)/libmoq/.deps/picoquic-ci/picotls/build

CFLAGS  := -O2 -Wall -Wextra -std=gnu11 \
           -I$(MOQ_PICOQUIC_SOURCE_DIR)/picoquic \
           -I$(MOQ_PICOQUIC_SOURCE_DIR)/loglib \
           $(shell pkg-config --cflags libmoq)

# libmoq.pc omits picotls-fusion even though libpicoquic-core references it,
# but picotls only builds fusion on some hosts, so link it when it is there.
PICOTLS_FUSION := $(wildcard $(MOQ_PICOTLS_PREFIX)/libpicotls-fusion.a)

LDLIBS  := $(shell pkg-config --libs libmoq) -L$(MOQ_PICOTLS_PREFIX) \
           $(if $(PICOTLS_FUSION),-lpicotls-fusion,) -lpthread

HEADERS := session_flow.h track_table.h catalog.h media_sink.h sei.h \
           metrics.h dump.h log.h

$(BINARY): $(SOURCES) $(HEADERS)
	$(CC) $(CFLAGS) -o $@ $(SOURCES) $(LDLIBS)

clean:
	rm -f $(BINARY)

.PHONY: clean
