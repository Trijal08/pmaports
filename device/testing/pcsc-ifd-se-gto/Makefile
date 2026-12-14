# libse-gto (Gemalto/Thales, Apache-2.0, from AOSP hardware/st/secure_element2)
# plus the pcsc-lite reader driver around it, linked into one IFD handler.
CC ?= cc
CFLAGS ?= -O2
PCSC_CFLAGS ?= $(shell pkg-config --cflags libpcsclite)
LIB = libifd-se-gto.so
SRCS = ifdhandler.c libse-gto.c iso7816_t1.c transport.c spi.c checksum.c log.c

all: $(LIB)

$(LIB): $(SRCS)
	$(CC) $(CFLAGS) $(CPPFLAGS) -fPIC -shared \
		-include linux/types.h -Iinclude -I. $(PCSC_CFLAGS) \
		-Wl,--version-script=ifdhandler.map $(LDFLAGS) -o $@ $(SRCS) -lpthread

clean:
	rm -f $(LIB)
