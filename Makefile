.PHONEY: clean run

all: help

help: 
	@echo make [ clean macpaste run ]

clean:
	-rm -f macpaste

macpaste: macpaste.m
	clang -O2 -fobjc-arc -framework AppKit -framework ApplicationServices -o macpaste macpaste.m

run:
	./macpaste
