.PHONEY: clean run

all: help

help: 
	@echo make [ clean macpaste run ]

clean:
	-rm -f macpaste

# Signing identity. macOS keeps Accessibility/Input Monitoring grants for a
# signed program as long as it still satisfies its "designated requirement".
# The default ad-hoc requirement is the exact binary hash, so every rebuild
# would lose the grants; requiring only this identifier lets them survive.
SIGN_ID = com.local.macpaste.bin

macpaste: macpaste.m
	clang -O2 -fobjc-arc -DMACPASTE_BUILD='"$(shell date +%Y%m%d-%H%M%S)"' \
		-framework AppKit -framework ApplicationServices -o macpaste macpaste.m
	codesign --force --sign - --identifier $(SIGN_ID) \
		-r='designated => identifier "$(SIGN_ID)"' macpaste

run:
	./macpaste
