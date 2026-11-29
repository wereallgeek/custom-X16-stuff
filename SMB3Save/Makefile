# SMB3SAVE.PRG - save slot manager for SMB3+ (Commander X16)
# Needs only ca65 and ld65 from cc65.
all: SMB3SAVE.PRG

smb3save.o: smb3save.s
	ca65 --cpu 65C02 -l smb3save.lst -o smb3save.o smb3save.s

SMB3SAVE.PRG: smb3save.o smb3save.cfg
	ld65 -C smb3save.cfg -m smb3save.map -o SMB3SAVE.PRG smb3save.o

clean:
	rm -f smb3save.o smb3save.lst smb3save.map SMB3SAVE.PRG
	find . -maxdepth 1 -name '*:Zone.Identifier' -delete

.PHONY: all clean
