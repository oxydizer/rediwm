out := ../../zig-out/native-scene

.PHONY: smoke
smoke:
	$(MAKE) -C ../../src/native all $(out)/xdg-client.h
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -I$(out) client.c $(out)/xdg.c \
		$(shell pkg-config --cflags --libs wayland-client) -o $(out)/client
	python3 smoke.py $(out)
