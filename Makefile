# Cross-compile on macOS/Linux with bebbo's m68k-amigaos-gcc (https://github.com/AmigaPorts)
CC     = m68k-amigaos-gcc
CFLAGS = -noixemul -O2 -m68000 -Wall -Wno-pointer-sign -Wno-discarded-qualifiers

Amigalink: amigalink.c
	$(CC) $(CFLAGS) -o $@ $< -s

clean:
	rm -f Amigalink
