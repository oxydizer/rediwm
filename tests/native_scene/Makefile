out := ../../zig-out/native-scene

.PHONY: smoke
smoke:
	$(MAKE) -C ../../src/native all $(out)/xdg-client.h $(out)/viewporter-client.h
	$(CC) -std=c11 -Wall -Wextra -Werror $(CFLAGS) -UNDEBUG -Wno-unused-parameter -I$(out) client.c input.c tree.c $(out)/xdg.c $(out)/viewporter.c \
		$(shell pkg-config --cflags --libs wayland-client) -o $(out)/client
	python3 smoke.py $(out)

.PHONY: nested
nested: smoke
	$(MAKE) -C ../../src/native nested
	python3 smoke.py $(out) --nested

.PHONY: outer
outer: nested
	python3 outer.py $(out)

.PHONY: isolated
isolated: nested
	python3 outer.py $(out) --isolated

.PHONY: interop
interop: nested
	python3 outer.py $(out) --interop
