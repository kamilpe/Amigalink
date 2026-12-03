# Cross-compile with bebbo's m68k-amigaos-gcc (https://github.com/AmigaPorts)
# NOTE: AmigaOS 2.0+ is required (GadTools/ASL). Do NOT use -mcrt=nix13 (Kickstart 1.3 headers hide 2.0 APIs).
CC     = m68k-amigaos-gcc
CFLAGS = -O2 -m68000 -msoft-float -mcrt=nix20 -Wall -Wno-pointer-sign -Wno-discarded-qualifiers

AmigaLink: amigalink.c
	$(CC) $(CFLAGS) -o $@ $< -s

clean:
	rm -f AmigaLink
