; SMB3SAVE.PRG - save slot manager for SMB3+ (Commander X16)
;
; Reads the six save slots of the cartridge EEPROM (24CL128, I2C address $50), shows a summary of
; each one, and can download a slot to a .M3S file, upload a .M3S file into a slot, or erase a slot.
; A .M3S file is the raw 512 byte slot image.  Slots 1-3 are 1 player games, slots 4-6 2 player games
; (slot n lives at EEPROM address (n-1)*$200).
;
; Only the KERNAL is used (screen output, keyboard, files), the screen mode that is active is kept.

.setcpu "65C02"

; Strings are plain ASCII = the PETSCII "unshifted" codes the keyboard gives (A-Z = $41-$5A).
.repeat 256, i
	.charmap i, i
.endrep

; ---------------------------------------------------------------------------
; KERNAL
; ---------------------------------------------------------------------------
SETLFS      = $FFBA
SETNAM      = $FFBD
OPEN        = $FFC0
CLOSE       = $FFC3
CHKIN       = $FFC6
CHKOUT      = $FFC9
CLRCHN      = $FFCC
CHRIN       = $FFCF
CHROUT      = $FFD2
GETIN       = $FFE4
READST      = $FFB7
STOP        = $FFE1
PLOT        = $FFF0
SCREEN_MODE = $FF5F

DEVICE      = 8             ; SD card
LFN_FILE    = 2
LFN_CMD     = 15

; PETSCII control codes
C_WHITE  = $05
C_RED    = $1C
C_GREEN  = $1E
C_YELLOW = $9E
C_ORANGE = $81
C_LRED   = $96
C_BROWN  = $95
C_GRAY   = $98
C_LGRAY  = $9B
C_CYAN   = $9F
C_PURPLE = $9C
C_LBLUE  = $9A
RVS_ON   = $12
RVS_OFF  = $92
K_CLR    = $93
K_UP     = $91
K_DOWN   = $11
K_DEL    = $14
K_CR     = $0D
K_STOP   = $03
K_LEFT   = $9D
K_RIGHT  = $1D
HLINE    = $C0

; hardware: the EEPROM sits on the same I2C bus as the SMC (SDA = VIA1 PA0, SCL = VIA1 PA1)
VIA1_PA   = $9F01
VIA1_DDRA = $9F03
SDA_BIT   = $01
SCL_BIT   = $02
EE_W      = $A0
EE_R      = $A1

IMG_VERSION = 5             ; image format version written by SMB3+ (save.s)
NUM_SLOTS   = 6
MAX_FILES   = 32
NAME_LEN    = 12            ; user part of the file name (".M3S" is added)

; slot states
ST_EMPTY   = 0
ST_VALID   = 1
ST_CORRUPT = 2
ST_OTHER   = 3              ; other image version
ST_UNKNOWN = 4              ; not an SMB3+ image
ST_ERROR   = 5              ; EEPROM read error

; ---------------------------------------------------------------------------
; zero page ($30-$7F is free for programs on the X16)
; ---------------------------------------------------------------------------
.segment "ZEROPAGE"
p0:     .res 2
p1:     .res 2
p2:     .res 2
tmp:    .res 1
tmp2:   .res 1
cnt:    .res 1
lm:     .res 1              ; left margin (centres the 40 column layout)
scrw:   .res 1
scrh:   .res 1
sel:    .res 1              ; selected slot 0..5
cur:    .res 1
pl:     .res 1
ibase:  .res 1
shift:  .res 1              ; I2C shift register
eeh:    .res 1              ; EEPROM address
eel:    .res 1
pg:     .res 1
wc:     .res 2
rc:     .res 2
nlen:   .res 1              ; length of the name being edited
flen:   .res 1              ; length of fname
dcount: .res 1
dtop:   .res 1
dsel:   .res 1
dfirst: .res 1
dquote: .res 1
dlen:   .res 1
dose0:  .res 1
dose1:  .res 1
warn:   .res 1
wide:   .res 1              ; 1 = 80 column layout (lists left, summary right)
rm:     .res 1              ; row multiplier (2 = rows are spaced out on a tall screen)
rtop:   .res 1              ; first screen row of the layout
pcolx:  .res 1              ; column offset of the summary panel (40 in the wide layout)
stopok: .res 1              ; 1 = the KERNAL STOP routine can be used to detect ESC
p3:     .res 2
sc0:    .res 1              ; 24 bit work value (big endian like the score in the image)
sc1:    .res 1
sc2:    .res 1
t1:     .res 1
t2:     .res 1
esel:   .res 1              ; editor: selected field
etop:   .res 1              ; editor: first visible field
fcnt:   .res 1              ; editor: number of fields
fid:    .res 1              ; editor: field being drawn / changed
idx:    .res 1              ; editor: item slot
dsg:    .res 1              ; editor: 0 = add, 1 = subtract
dstp:   .res 1              ; editor: 0 = normal step, 1 = big step, 2 = fine step
fsrc:   .res 1              ; 1 = the file to write comes from the editor buffer (tmpimg)

; ---------------------------------------------------------------------------
.segment "BSS"
images:   .res NUM_SLOTS*512        ; cached slot images ($6000, page aligned)
tmpimg:   .res 512                  ; image being uploaded
slotst:   .res NUM_SLOTS
namebuf:  .res 16
fname:    .res 24
cmdbuf:   .res 40
dtemp:    .res 20
dirnames: .res MAX_FILES*17

; ---------------------------------------------------------------------------
.segment "LOADADDR"
	.word $0801

.segment "EXEHDR"
	.word @next
	.word 10
	.byte $9E, "2061", 0            ; 10 SYS2061
@next:	.word 0

.segment "CODE"

; ---------------------------------------------------------------------------
; macros
; ---------------------------------------------------------------------------
.macro STR lbl
	lda #<lbl
	ldx #>lbl
	jsr prints
.endmacro

.macro AT row, col
	ldx #row
	ldy #col
	jsr gotoxy
.endmacro

.macro sda_low
	lda #SDA_BIT
	tsb VIA1_DDRA
.endmacro
.macro sda_high
	lda #SDA_BIT
	trb VIA1_DDRA
.endmacro
.macro scl_low
	lda #SCL_BIT
	tsb VIA1_DDRA
.endmacro
.macro scl_high
	lda #SCL_BIT
	trb VIA1_DDRA
.endmacro

; ---------------------------------------------------------------------------
; entry
; ---------------------------------------------------------------------------
start:
	sec
	jsr SCREEN_MODE			; X = columns, Y = rows of the current mode (kept as is)
	stx scrw
	sty scrh
	stz wide
	stz pcolx
	lda scrw
	cmp #80
	bcc @narrow
	lda #1
	sta wide			; 80 columns: slot lists on the left, summary on the right
	lda #40
	sta pcolx
	lda scrw
	sec
	sbc #80
	lsr a
	sta lm
	lda #17				; logical rows used by the wide layout
	bra @rows
@narrow:
	lda scrw
	sec
	sbc #40
	bcs @m
	lda #0
@m:	lsr a
	sta lm
	lda #28				; logical rows used by the narrow layout
@rows:	sta tmp
	lda #1
	sta rm
	lda tmp
	asl a
	cmp scrh
	beq @dbl
	bcs @one
@dbl:	lda #2				; tall screen: space the rows out
	sta rm
@one:	lda tmp
	ldx rm
	cpx #2
	bne @r1
	asl a
@r1:	sta tmp2
	lda scrh
	sec
	sbc tmp2
	bcs @r2
	lda #0
@r2:	lsr a
	sta rtop

	stz stopok
	stz fsrc
	jsr STOP			; if it already reports "pressed" with no key down, do not trust it
	beq @nostop
	lda #1
	sta stopok
@nostop:
	lda #K_CLR
	jsr putc
	lda #C_WHITE
	jsr putc

	jsr ee_probe
	bcc @have
	AT 5, 2
	STR s_noee1
	AT 7, 2
	STR s_noee2
	AT 9, 2
	STR s_anykey
	jsr getkey
	jmp quit

@have:
	stz sel
	ldx #0
@rd:	phx
	txa
	jsr load_slot
	plx
	inx
	cpx #NUM_SLOTS
	bne @rd

	jsr draw_static
	jsr draw_all
	jsr draw_panel

main:
	jsr getkey
	cmp #K_UP
	bne @m1
	lda sel
	beq main
	ldx sel
	dex
	jmp m_sel
@m1:	cmp #K_DOWN
	bne @m2
	lda sel
	cmp #5
	bcs main
	ldx sel
	inx
	jmp m_sel
@m2:	cmp #'1'
	bcc @m3
	cmp #'7'
	bcs @m3
	sec
	sbc #'1'
	tax
	jmp m_sel
@m3:	cmp #'D'
	bne @m4
	jsr cmd_down
	jmp main
@m4:	cmp #'U'
	bne @m5
	jsr cmd_up
	jmp main
@m5:	cmp #'X'
	bne @m6
	jsr cmd_erase
	jmp main
@m6:	cmp #'Q'
	beq quit
	cmp #K_STOP
	beq quit
	cmp #'E'
	bne @m7
	jsr cmd_edit
	jmp main
@m7:	cmp #'A'
	bne @m8
	jsr cmd_adv
	jmp main
@m8:	cmp #'R'
	bne @m9
	lda sel				; reload the selected slot from the EEPROM
	jsr load_slot
	lda sel
	jsr draw_slot
	jsr draw_panel
	jsr msg_clear
	jmp main
@m9:	cmp #K_CR
	beq @mx
	jsr show_key			; unknown key: show its code
@mx:	jmp main

m_sel:	lda sel
	pha
	stx sel
	pla
	jsr draw_slot			; the old row loses its highlight
	lda sel
	jsr draw_slot
	jsr draw_panel
	jsr msg_clear
	jmp main

quit:	jsr CLRCHN
	lda #C_WHITE
	jsr putc
	lda #K_CLR
	jsr putc
	rts				; back to BASIC

; ---------------------------------------------------------------------------
; keyboard / text helpers
; ---------------------------------------------------------------------------
; wait for a key; letters come back as $41-$5A whatever shift / charset
getkey:
@w:	jsr GETIN
	bne @got
	lda stopok
	beq @w
	jsr STOP			; Z set = the STOP key (ESC) is down
	bne @w
	lda #K_STOP
	rts
@got:	cmp #$1B			; ESC as an ASCII code
	bne @n1
	lda #K_STOP
	rts
@n1:	cmp #$C1
	bcc @a
	cmp #$DB
	bcs @a
	and #$7F
@a:	cmp #$61
	bcc @b
	cmp #$7B
	bcs @b
	sec
	sbc #$20
@b:	rts

; CHROUT that keeps A, X and Y
putc:	pha
	phx
	phy
	jsr CHROUT
	ply
	plx
	pla
	rts

; X = logical row, Y = logical column.  In the wide layout the summary panel (logical rows 12-21)
; moves to the right half at the top, and the message / help lines come up under the lists.
gotoxy:	lda wide
	beq @map
	cpx #12
	bcc @w1
	cpx #22
	bcs @w1
	txa
	sec
	sbc #10
	tax
	tya
	clc
	adc #40
	tay
	bra @map
@w1:	cpx #23
	bne @w2
	ldx #13
	bra @map
@w2:	cpx #25
	bne @w3
	ldx #14
	bra @map
@w3:	cpx #26
	bne @w4
	ldx #15
	bra @map
@w4:	cpx #27
	bne @map
	ldx #16
@map:	txa
	ldx rm
	cpx #2
	bne @r
	asl a
@r:	clc
	adc rtop
	tax
	tya
	clc
	adc lm
	tay
	clc
	jsr PLOT
	rts

; print the zero terminated string at A (low) / X (high)
prints:	sta p1
	stx p1+1
	ldy #0
@l:	lda (p1),y
	beq @d
	jsr putc
	iny
	bne @l
@d:	rts

; X spaces
spaces:	cpx #0
	beq @d
@l:	lda #' '
	jsr putc
	dex
	bne @l
@d:	rts

; pad with spaces up to column A (relative to the left margin)
padto:	clc
	adc lm
	sta tmp
	sec
	jsr PLOT			; Y = current column
	sty tmp2
	lda tmp
	sec
	sbc tmp2
	bcc @d
	beq @d
	tax
	jsr spaces
@d:	rts

; A = 0..255, no leading zeros
pdec:	ldx #0
	stx tmp2
	ldx #100
	jsr pdig
	ldx #10
	jsr pdig
	clc
	adc #'0'
	jmp putc

pdig:	ldy #0
	stx tmp
@s:	cmp tmp
	bcc @e
	sbc tmp
	iny
	bra @s
@e:	pha
	cpy #0
	bne @p
	lda tmp2
	beq @n
@p:	lda #1
	sta tmp2
	tya
	clc
	adc #'0'
	jsr putc
@n:	pla
	rts

; A = 0..255, right aligned in 3 columns
pdec3:	cmp #100
	bcs @go
	pha
	lda #' '
	jsr putc
	pla
	cmp #10
	bcs @go
	pha
	lda #' '
	jsr putc
	pla
@go:	jmp pdec

; ---------------------------------------------------------------------------
; drawing
; ---------------------------------------------------------------------------
; rows used: 0 title, 1 rule, 2 "1 PLAYER", 3-5 slots, 7 "2 PLAYERS", 8-10 slots, 11 rule,
;            12-21 panel, 23 message, 25-26 help
PANEL_TOP = 12
PANEL_BOT = 21
MSG_ROW   = 23

draw_static:
	lda #K_CLR
	jsr putc
	ldx #0
	ldy #12
	lda wide
	beq @t
	ldy #32
@t:	jsr gotoxy
	STR s_title
	AT 1, 1
	lda wide
	bne @w
	jsr hline
	bra @h
@w:	ldx #78
	jsr hline_n
@h:	AT 2, 1
	STR s_1p
	AT 7, 1
	STR s_2p
	lda wide
	bne @sep
	AT 11, 1
	jsr hline
	bra @help
@sep:	lda #2				; vertical rule between the lists and the summary
	sta cnt
@v:	ldx cnt
	ldy #39
	jsr gotoxy
	lda #C_LGRAY
	jsr putc
	lda #$DD
	jsr putc
	inc cnt
	lda cnt
	cmp #12
	bne @v
	lda #C_WHITE
	jsr putc
@help:	AT 25, 1
	STR s_help1
	AT 26, 1
	STR s_help2
	AT 27, 1
	STR s_help3
	rts

hline:	ldx #38
hline_n:
	lda #C_LGRAY
	jsr putc
@l:	lda #HLINE
	jsr putc
	dex
	bne @l
	lda #C_WHITE
	jmp putc

draw_all:
	ldx #0
@l:	phx
	txa
	jsr draw_slot
	plx
	inx
	cpx #NUM_SLOTS
	bne @l
	rts

; A = slot
draw_slot:
	sta cur
	tax
	lda rowtab,x
	tax
	ldy #1
	jsr gotoxy
	lda cur
	cmp sel
	bne @n
	lda #RVS_ON
	jsr putc
@n:	lda #C_WHITE
	jsr putc
	lda #' '
	jsr putc
	STR s_slot
	lda cur
	clc
	adc #'1'
	jsr putc
	lda #' '
	jsr putc
	jsr putc
	ldx cur
	lda slotst,x
	cmp #ST_VALID
	bne @o
	lda cur
	jsr setimg
	STR s_world
	ldy #5
	lda (p0),y
	clc
	adc #'1'
	jsr putc
	lda #' '
	jsr putc
	jsr putc
	ldy #7
	lda (p0),y
	jsr pdec3
	lda #'%'
	jsr putc
	bra @pad
@o:	tax
	lda stxt_lo,x
	pha
	lda stxt_hi,x
	tax
	pla
	jsr prints
@pad:	lda #38
	jsr padto
	lda #RVS_OFF
	jsr putc
	lda #C_WHITE
	jmp putc

rowtab:	.byte 3, 4, 5, 8, 9, 10

; p0 = image of slot A (images + A*512)
setimg:	asl a
	clc
	adc #>images
	sta p0+1
	stz p0
	rts

clr_panel:
	ldx #PANEL_TOP
@l:	phx
	ldy #0
	jsr gotoxy
	ldx #40
	jsr spaces
	plx
	inx
	cpx #(PANEL_BOT+1)
	bne @l
	rts

msg_clear:
	AT MSG_ROW, 0
	ldx #40
	jmp spaces

; message at A / X (the string starts with its colour code)
show_msg:
	pha
	phx
	jsr msg_clear
	AT MSG_ROW, 1
	plx
	pla
	jsr prints
	lda #C_WHITE
	jmp putc

; ---------------------------------------------------------------------------
; summary of the selected slot
; ---------------------------------------------------------------------------
draw_panel:
	jsr clr_panel
	AT 12, 1
	lda #C_YELLOW
	jsr putc
	STR s_slot
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #C_WHITE
	jsr putc
	ldx sel
	lda slotst,x
	cmp #ST_VALID
	beq @valid
	pha
	AT 14, 1
	pla
	tax
	lda stxt_lo,x
	pha
	lda stxt_hi,x
	tax
	pla
	jsr prints
	ldx sel
	lda slotst,x
	cmp #ST_CORRUPT
	bcc @ret			; empty / valid: nothing to explain
	cmp #ST_ERROR
	bcs @ret
	jmp diag_slot
@ret:	rts

@valid:	lda sel
	jsr setimg
	; game type
	lda #' '
	jsr putc
	jsr putc
	ldy #6
	lda (p0),y
	cmp #2
	beq @two
	STR s_g1
	bra @w
@two:	STR s_g2
@w:	; world and progress bar
	AT 13, 1
	STR s_world
	ldy #5
	lda (p0),y
	clc
	adc #'1'
	jsr putc
	lda #' '
	jsr putc
	jsr putc
	; bar: 20 cells, one per 5 %
	ldy #7
	lda (p0),y
	ldx #0
@d5:	cmp #5
	bcc @dn
	sbc #5
	inx
	bra @d5
@dn:	stx tmp
	ldy #0
@bar:	cpy tmp
	bcc @fill
	lda #C_GRAY
	bra @bp
@fill:	lda #C_GREEN
@bp:	jsr putc
	lda #RVS_ON
	jsr putc
	lda #' '
	jsr putc
	lda #RVS_OFF
	jsr putc
	iny
	cpy #20
	bne @bar
	lda #C_WHITE
	jsr putc
	lda #' '
	jsr putc
	ldy #7
	lda (p0),y
	jsr pdec3
	lda #'%'
	jsr putc
	; players
	ldx #0
	jsr draw_pl
	ldy #6
	lda (p0),y
	cmp #2
	bne @done
	ldx #1
	jsr draw_pl
@done:	rts

; X = player (0 Mario, 1 Luigi): status line, items line, cards line
draw_pl:
	stx pl
	lda #15
	clc
	adc pl
	tax
	ldy #1
	jsr gotoxy
	lda #C_WHITE
	jsr putc
	jsr pl_name
	STR s_lives
	lda pl
	clc
	adc #8
	tay
	lda (p0),y
	jsr pdec3
	STR s_coins
	ldy #172
	lda pl
	beq @c
	ldy #207
@c:	lda (p0),y
	jsr pdec3
	ldy #4
	lda (p0),y			; Player_Current: who plays next
	cmp pl
	bne @items
	lda #C_YELLOW
	jsr putc
	STR s_next
@items:	; items row 18 + 2*pl
	lda pl
	asl a
	clc
	adc #18
	tax
	ldy #1
	jsr gotoxy
	lda #C_WHITE
	jsr putc
	jsr pl_name
	lda #138
	ldx pl
	beq @ib
	lda #173
@ib:	sta ibase
	stz cnt
@il:	lda ibase
	clc
	adc cnt
	tay
	lda (p0),y
	beq @is
	cmp #14
	bcc @ok
	lda #14
@ok:	tax
	lda itm_col,x
	jsr putc
	lda itm_chr,x
	jsr putc
@is:	inc cnt
	lda cnt
	cmp #28
	bne @il
	; cards row 19 + 2*pl
	lda pl
	asl a
	clc
	adc #19
	tax
	ldy #1
	jsr gotoxy
	lda #C_LGRAY
	jsr putc
	STR s_cards
	lda #166
	ldx pl
	beq @cb
	lda #201
@cb:	sta ibase
	stz cnt
@cl:	lda ibase
	clc
	adc cnt
	tay
	lda (p0),y
	cmp #4
	bcc @co
	lda #4
@co:	tax
	lda card_col,x
	jsr putc
	lda card_chr,x
	jsr putc
	lda #' '
	jsr putc
	inc cnt
	lda cnt
	cmp #3
	bne @cl
	lda #C_WHITE
	jmp putc

pl_name:
	lda pl
	bne @l
	STR s_mario
	rts
@l:	STR s_luigi
	rts

; ---------------------------------------------------------------------------
; bit banged I2C (about 100 kHz at 8 MHz).  The lines are only driven low or released.
; Interrupts are off while a transfer burst runs: the KERNAL talks to the SMC on this bus.
; ---------------------------------------------------------------------------
i2c_delay:
	nop
	nop
	nop
	nop
	nop
	nop
	rts

i2c_start:
	sda_high
	scl_high
	jsr i2c_delay
	sda_low
	jsr i2c_delay
	scl_low
	jsr i2c_delay
	rts

i2c_stop:
	sda_low
	jsr i2c_delay
	scl_high
	jsr i2c_delay
	sda_high
	jsr i2c_delay
	rts

; send A; carry set on return = no ACK.  Keeps Y.
i2c_send:
	sta shift
	ldx #8
@bit:	asl shift
	bcs @one
	sda_low
	bra @clk
@one:	sda_high
@clk:	jsr i2c_delay
	scl_high
	jsr i2c_delay
	scl_low
	dex
	bne @bit
	sda_high
	jsr i2c_delay
	scl_high
	jsr i2c_delay
	lda VIA1_PA
	and #SDA_BIT
	clc
	beq @ack
	sec
@ack:	php
	scl_low
	jsr i2c_delay
	plp
	rts

; read a byte into A.  Carry set on entry = NACK (last byte).  Keeps Y.
i2c_recv:
	php
	sda_high
	ldx #8
@bit:	jsr i2c_delay
	scl_high
	jsr i2c_delay
	lda VIA1_PA
	and #SDA_BIT
	cmp #1
	rol shift
	scl_low
	dex
	bne @bit
	plp
	bcs @nack
	sda_low
	bra @clk
@nack:	sda_high
@clk:	jsr i2c_delay
	scl_high
	jsr i2c_delay
	scl_low
	sda_high
	jsr i2c_delay
	lda shift
	rts

; ---------------------------------------------------------------------------
; EEPROM
; ---------------------------------------------------------------------------
; is the EEPROM there?  carry clear = it answered
ee_probe:
	php
	sei
	jsr i2c_start
	lda #EE_W
	jsr i2c_send
	php
	jsr i2c_stop
	pla
	tax
	plp
	txa
	lsr a				; carry = 1: no ACK
	rts

; wait until the EEPROM answers again after a write (ack polling).  carry set = timeout
ee_wait:
	lda #<2000
	sta wc
	lda #>2000
	sta wc+1
@p:	jsr i2c_start
	lda #EE_W
	jsr i2c_send
	php
	jsr i2c_stop
	plp
	bcc @ok
	lda wc
	bne @d
	dec wc+1
@d:	dec wc
	lda wc
	ora wc+1
	bne @p
	sec
	rts
@ok:	clc
	rts

; write cnt (1..64, inside one 64 byte page) bytes from (p0) to address eeh:eel.  carry set = failed
ee_write:
	php
	sei
	jsr i2c_start
	lda #EE_W
	jsr i2c_send
	bcs @fail
	lda eeh
	jsr i2c_send
	bcs @fail
	lda eel
	jsr i2c_send
	bcs @fail
	ldy #0
@b:	lda (p0),y
	jsr i2c_send
	bcs @fail
	iny
	cpy cnt
	bne @b
	jsr i2c_stop
	jsr ee_wait			; (still with interrupts off: about 5 ms)
	lda #0
	rol a				; A = 1 if the wait timed out
	tax
	plp				; (restores the caller's flags, carry included)
	txa
	lsr a				; carry = result of ee_wait
	rts
@fail:	jsr i2c_stop
	plp
	sec
	rts

; read cnt (1..64) bytes from address eeh:eel to (p0).  carry set = failed
ee_read:
	php
	sei
	jsr i2c_start
	lda #EE_W
	jsr i2c_send
	bcs @fail
	lda eeh
	jsr i2c_send
	bcs @fail
	lda eel
	jsr i2c_send
	bcs @fail
	jsr i2c_start			; repeated start
	lda #EE_R
	jsr i2c_send
	bcs @fail
	ldx cnt
	dex
	stx tmp				; index of the last byte
	ldy #0
@b:	cpy tmp
	clc
	bne @a
	sec				; last byte: NACK
@a:	jsr i2c_recv
	sta (p0),y
	iny
	cpy cnt
	bne @b
	jsr i2c_stop
	plp
	clc
	rts
@fail:	jsr i2c_stop
	plp
	sec
	rts

; advance the EEPROM address by 64 and the buffer pointer p0 by 64
next_page:
	clc
	lda p0
	adc #64
	sta p0
	bcc @a
	inc p0+1
@a:	clc
	lda eel
	adc #64
	sta eel
	bne @b
	inc eeh
@b:	rts

; eeh:eel = start of slot A
slot_addr:
	asl a
	sta eeh
	stz eel
	rts

; read the whole slot A into its cache (images).  carry set = failed
rd_slot:
	pha
	jsr setimg
	pla
	jsr slot_addr
	lda #64
	sta cnt
	lda #8
	sta pg
@l:	jsr ee_read
	bcs @f
	jsr next_page
	dec pg
	bne @l
	clc
@f:	rts

; write the 512 byte image at p0 to slot A.  carry set = failed
wr_slot:
	jsr slot_addr
	lda #64
	sta cnt
	lda #8
	sta pg
@l:	jsr ee_write
	bcs @f
	jsr next_page
	dec pg
	bne @l
	clc
@f:	rts

; ---------------------------------------------------------------------------
; slot state
; ---------------------------------------------------------------------------
; classify the image at p0: A = ST_xxx
classify:
	ldy #0
	lda (p0),y
	cmp #$53			; "S"
	bne @nm
	iny
	lda (p0),y
	cmp #$33			; "3"
	bne @nm
	iny
	lda (p0),y
	cmp #IMG_VERSION
	bne @ver
	iny
	lda (p0),y
	bne @ver
	; checksum: byte 511 = sum of bytes 0..510
	lda #0
	ldy #0
@s1:	clc
	adc (p0),y
	iny
	bne @s1
	inc p0+1
@s2:	clc
	adc (p0),y
	iny
	cpy #255
	bne @s2
	cmp (p0),y
	php
	dec p0+1
	plp
	bne @bad
	lda #ST_VALID
	rts
@bad:	lda #ST_CORRUPT
	rts
@ver:	lda #ST_OTHER
	rts
@nm:	ldy #0				; erased: the first four bytes are $FF
	lda #$FF
@e:	and (p0),y
	iny
	cpy #4
	bne @e
	cmp #$FF
	bne @unk
	lda #ST_EMPTY
	rts
@unk:	lda #ST_UNKNOWN
	rts

; read slot A and set its state
load_slot:
	sta cur
	jsr rd_slot
	bcs @err
	lda cur
	jsr setimg
	jsr classify
	bra @set
@err:	lda #ST_ERROR
@set:	ldx cur
	sta slotst,x
	rts

; ---------------------------------------------------------------------------
; files (KERNAL / CMDR-DOS)
; ---------------------------------------------------------------------------
; read the drive status.  dose0/dose1 = first two characters ("00" = OK).  carry set = not OK
dos_status:
	lda #'?'
	sta dose0
	sta dose1
	lda #0
	ldx #0
	ldy #0
	jsr SETNAM
	lda #LFN_CMD
	ldx #DEVICE
	ldy #15
	jsr SETLFS
	jsr OPEN
	bcs @err
	ldx #LFN_CMD
	jsr CHKIN
	jsr CHRIN
	sta dose0
	jsr CHRIN
	sta dose1
@d:	jsr CHRIN			; skip the rest of the line
	cmp #K_CR
	beq @e
	jsr READST
	beq @d
@e:	jsr CLRCHN
	lda #LFN_CMD
	jsr CLOSE
	lda dose0
	cmp #'0'
	bne @err
	lda dose1
	cmp #'0'
	bne @err
	clc
	rts
@err:	sec
	rts

; fname = namebuf (nlen characters) + ".M3S"
build_fname:
	ldx #0
@c:	cpx nlen
	beq @e
	lda namebuf,x
	sta fname,x
	inx
	bra @c
@e:	ldy #0
@x:	lda s_ext,y
	sta fname,x
	beq @d
	inx
	iny
	bra @x
@d:	stx flen
	rts

; does fname exist?  carry clear = yes
file_exists:
	lda flen
	ldx #<fname
	ldy #>fname
	jsr SETNAM
	lda #LFN_FILE
	ldx #DEVICE
	ldy #2
	jsr SETLFS
	jsr OPEN
	jsr dos_status
	lda #0
	rol a
	pha
	lda #LFN_FILE
	jsr CLOSE
	pla
	lsr a
	rts

; write the 512 bytes at p0 to fname (replacing it).  carry set = failed (dose0/1 = drive status)
write_file:
	lda #'@'
	sta cmdbuf
	lda #':'
	sta cmdbuf+1
	ldx #0
@c:	lda fname,x
	beq @e
	sta cmdbuf+2,x
	inx
	bra @c
@e:	ldy #0
@s:	lda s_sw,y
	sta cmdbuf+2,x
	beq @d
	inx
	iny
	bra @s
@d:	txa
	clc
	adc #2
	ldx #<cmdbuf
	ldy #>cmdbuf
	jsr SETNAM
	lda #LFN_FILE
	ldx #DEVICE
	ldy #2
	jsr SETLFS
	jsr OPEN
	jsr dos_status
	bcs @fail
	ldx #LFN_FILE
	jsr CHKOUT
	ldy #0
	lda #2
	sta cnt
@pg:	lda (p0),y
	jsr putc			; goes to the file
	iny
	bne @pg
	inc p0+1
	dec cnt
	bne @pg
	jsr CLRCHN
	lda #LFN_FILE
	jsr CLOSE
	jmp dos_status			; errors reported when closing (disk full...)
@fail:	lda dose0
	pha
	lda dose1
	pha
	lda #LFN_FILE
	jsr CLOSE
	pla
	sta dose1
	pla
	sta dose0
	sec
	rts

; read fname (must be exactly 512 bytes) to p0.  carry set = failed, A = 1 drive error, 2 size, 3 I/O
read_file:
	lda flen
	ldx #<fname
	ldy #>fname
	jsr SETNAM
	lda #LFN_FILE
	ldx #DEVICE
	ldy #2
	jsr SETLFS
	jsr OPEN
	jsr dos_status
	bcc @open
	lda #LFN_FILE
	jsr CLOSE
	lda #1
	sec
	rts
@open:	ldx #LFN_FILE
	jsr CHKIN
	stz rc
	stz rc+1
@l:	jsr CHRIN
	sta tmp
	jsr READST
	sta tmp2
	lda rc+1
	cmp #2
	bcs @skip			; more than 512 bytes: do not store
	lda tmp
	sta (p0)
	inc p0
	bne @skip
	inc p0+1
@skip:	inc rc
	bne @n
	inc rc+1
@n:	lda tmp2
	and #$40
	bne @eof
	lda tmp2
	bne @io
	lda rc+1
	cmp #3
	bcc @l				; a file this long is not ours
	bra @size
@eof:	lda rc+1
	cmp #2
	bne @size
	lda rc
	bne @size
	jsr @shut
	clc
	rts
@size:	jsr @shut
	lda #2
	sec
	rts
@io:	jsr @shut
	lda #3
	sec
	rts
@shut:	jsr CLRCHN
	lda #LFN_FILE
	jmp CLOSE

; list the *.M3S files of the current folder into dirnames.  carry set = failed
dir_load:
	stz dcount
	lda #7
	ldx #<s_dirname
	ldy #>s_dirname
	jsr SETNAM
	lda #LFN_FILE
	ldx #DEVICE
	ldy #0
	jsr SETLFS
	jsr OPEN
	bcc @opened
	jmp @fail
@opened:
	ldx #LFN_FILE
	jsr CHKIN
	jsr CHRIN			; load address
	jsr CHRIN
	lda #1
	sta dfirst
@line:	jsr CHRIN			; link
	sta tmp
	jsr READST
	bne @end
	jsr CHRIN
	ora tmp
	beq @end
	jsr CHRIN			; line number (blocks)
	jsr CHRIN
	stz dquote
	stz dlen
@ch:	jsr CHRIN
	sta tmp
	cmp #0
	beq @eol
	cmp #'"'
	bne @c1
	lda dquote
	eor #1
	sta dquote
	bra @st
@c1:	ldx dquote
	beq @st
	ldx dlen
	cpx #16
	bcs @st
	cmp #$C1			; names of files made on a PC come back as shifted letters
	bcc @sv
	cmp #$DB
	bcs @sv
	and #$7F
@sv:	sta dtemp,x
	inc dlen
@st:	jsr READST
	bne @end
	bra @ch
@eol:	lda dfirst			; the first line is the disk name
	beq @add
	stz dfirst
	bra @line
@add:	lda dlen
	beq @line
	lda dcount
	cmp #MAX_FILES
	bcs @line
	jsr dirptr
	ldy #0
@cp:	cpy dlen
	beq @z
	lda dtemp,y
	sta (p2),y
	iny
	bra @cp
@z:	lda #0
	sta (p2),y
	inc dcount
	bra @line
@end:	jsr CLRCHN
	lda #LFN_FILE
	jsr CLOSE
	clc
	rts
@fail:	lda #LFN_FILE
	jsr CLOSE
	sec
	rts

; p2 = dirnames + A*17
dirptr:	sta tmp
	lsr a
	lsr a
	lsr a
	lsr a
	sta p2+1
	lda tmp
	asl a
	asl a
	asl a
	asl a
	sta p2
	clc
	lda p2
	adc tmp
	sta p2
	lda p2+1
	adc #0
	sta p2+1
	clc
	lda p2
	adc #<dirnames
	sta p2
	lda p2+1
	adc #>dirnames
	sta p2+1
	rts

; ---------------------------------------------------------------------------
; dialogs
; ---------------------------------------------------------------------------
; Y / N.  carry clear = yes
confirm:
	jsr getkey
	cmp #'Y'
	beq @y
	cmp #'N'
	beq @n
	cmp #K_STOP
	bne confirm
@n:	sec
	rts
@y:	clc
	rts

; allowed in a file name: A-Z 0-9 -   (carry set = allowed).  Keeps X.
name_ok:
	cmp #'A'
	bcc @n1
	cmp #('Z'+1)
	bcc @y
@n1:	cmp #'0'
	bcc @n2
	cmp #('9'+1)
	bcc @y
@n2:	cmp #'-'
	beq @y
	clc
	rts
@y:	sec
	rts

set_default_name:
	ldx #0
@c:	lda s_slotname,x
	beq @d
	sta namebuf,x
	inx
	bra @c
@d:	lda sel
	clc
	adc #'1'
	sta namebuf,x
	inx
	stx nlen
	rts

; ask for the file name.  carry set = cancelled
prompt_name:
	jsr clr_panel
	AT 13, 1
	lda #C_YELLOW
	jsr putc
	STR s_pn1
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #C_WHITE
	jsr putc
	AT 17, 1
	STR s_pn2
	AT 18, 1
	STR s_pn3
@draw:	AT 15, 1
	STR s_pn4
	ldx #0
@p:	cpx nlen
	beq @pe
	lda namebuf,x
	jsr putc
	inx
	bra @p
@pe:	lda #RVS_ON
	jsr putc
	lda #' '
	jsr putc
	lda #RVS_OFF
	jsr putc
	STR s_ext
	ldx #4
	jsr spaces
@key:	jsr getkey
	cmp #K_CR
	beq @ok
	cmp #K_STOP
	beq @cancel
	cmp #K_DEL
	beq @del
	ldx nlen
	cpx #NAME_LEN
	bcs @key
	jsr name_ok
	bcc @key
	ldx nlen
	sta namebuf,x
	inc nlen
	bra @draw
@del:	lda nlen
	beq @key
	dec nlen
	bra @draw
@ok:	lda nlen
	beq @key
	clc
	rts
@cancel:
	sec
	rts

; keep the selected file (dsel) inside the visible window of 8 rows
scroll_fix:
	lda dsel
	cmp dtop
	bcs @a
	sta dtop
	rts
@a:	sec
	sbc dtop
	cmp #8
	bcc @d
	lda dsel
	sec
	sbc #7
	sta dtop
@d:	rts

draw_list:
	jsr clr_panel
	AT 12, 1
	lda #C_YELLOW
	jsr putc
	STR s_up_t
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #C_WHITE
	jsr putc
	stz cnt
@r:	lda dtop
	clc
	adc cnt
	cmp dcount
	bcs @nx
	sta tmp2
	lda #13
	clc
	adc cnt
	tax
	ldy #2
	jsr gotoxy
	lda tmp2
	cmp dsel
	bne @pn
	lda #RVS_ON
	jsr putc
@pn:	lda tmp2
	jsr dirptr
	lda p2
	ldx p2+1
	jsr prints
	lda #30
	clc
	adc pcolx
	jsr padto
	lda #RVS_OFF
	jsr putc
@nx:	inc cnt
	lda cnt
	cmp #8
	bne @r
	AT 21, 1
	lda #C_LGRAY
	jsr putc
	STR s_up_h
	lda #C_WHITE
	jmp putc

; choose a file.  carry set = cancelled; otherwise fname / flen are set
pick_file:
	stz dsel
	stz dtop
@draw:	jsr draw_list
@key:	jsr getkey
	cmp #K_UP
	bne @k1
	lda dsel
	beq @key
	dec dsel
	jsr scroll_fix
	bra @draw
@k1:	cmp #K_DOWN
	bne @k2
	lda dsel
	clc
	adc #1
	cmp dcount
	bcs @key
	sta dsel
	jsr scroll_fix
	bra @draw
@k2:	cmp #K_CR
	beq @ok
	cmp #K_STOP
	bne @key
	sec
	rts
@ok:	lda dsel
	jsr dirptr
	ldy #0
@c:	lda (p2),y
	sta fname,y
	beq @f
	iny
	bra @c
@f:	sty flen
	clc
	rts

; ---------------------------------------------------------------------------
; messages
; ---------------------------------------------------------------------------
msg_cancel:
	jsr draw_panel
	lda #<m_cancel
	ldx #>m_cancel
	jmp show_msg

err_dos:
	jsr draw_panel
	lda #<m_dos
	ldx #>m_dos
	jsr show_msg
	lda dose0
	jsr putc
	lda dose1
	jmp putc

; a warning line at row "warn": A / X = string
warn_line:
	pha
	phx
	ldx warn
	ldy #1
	jsr gotoxy
	plx
	pla
	jsr prints
	inc warn
	rts

; ---------------------------------------------------------------------------
; commands
; ---------------------------------------------------------------------------
; D: download the selected slot to a file
cmd_down:
	ldx sel
	lda slotst,x
	cmp #ST_EMPTY
	bne @1
	lda #<m_empty
	ldx #>m_empty
	jmp show_msg
@1:	cmp #ST_ERROR
	bne @2
	lda #<m_rderr
	ldx #>m_rderr
	jmp show_msg
@2:	cmp #ST_VALID
	beq @name
	jsr clr_panel			; not a valid save: the user decides
	AT 13, 1
	STR s_w_notvalid
	AT 15, 1
	STR s_q_dl
	jsr confirm
	bcs @cancel
@name:	jmp down_name
@cancel:
	jmp msg_cancel

; the file part of the download; fsrc = 1 writes the editor buffer instead of the slot
down_name:
	jsr set_default_name
	jsr prompt_name
	bcs @cancel
	jsr build_fname
	jsr file_exists
	bcs @write			; no such file
	jsr clr_panel
	AT 13, 1
	STR s_w_exists
	AT 15, 1
	STR s_q_over
	jsr confirm
	bcs @cancel
@write:	lda fsrc
	beq @fromslot
	lda #<tmpimg
	sta p0
	lda #>tmpimg
	sta p0+1
	bra @go
@fromslot:
	lda sel
	jsr setimg
@go:	jsr write_file
	bcs @fail
	jsr draw_panel
	lda #<m_saved
	ldx #>m_saved
	jsr show_msg
	lda #<fname
	ldx #>fname
	jsr prints
	lda #C_WHITE
	jmp putc
@fail:	jmp err_dos
@cancel:
	jmp msg_cancel

; U: upload a .M3S file into the selected slot
cmd_up:
	jsr dir_load
	bcs @derr
	lda dcount
	bne @pick
	lda #<m_nofiles
	ldx #>m_nofiles
	jmp show_msg
@derr:	lda #<m_direrr
	ldx #>m_direrr
	jmp show_msg
@pick:	jsr pick_file
	bcc @load
	jmp msg_cancel
@load:	lda #<tmpimg
	sta p0
	lda #>tmpimg
	sta p0+1
	jsr read_file
	bcc @check
	cmp #2
	bne @e3
	jsr draw_panel
	lda #<m_size
	ldx #>m_size
	jmp show_msg
@e3:	cmp #3
	bne @e1
	jsr draw_panel
	lda #<m_io
	ldx #>m_io
	jmp show_msg
@e1:	jmp err_dos

@check:	lda #<tmpimg
	sta p0
	lda #>tmpimg
	sta p0+1
	jsr classify
	sta ibase			; state of the file
	jsr clr_panel
	AT 13, 1
	lda #C_YELLOW
	jsr putc
	STR s_up1
	lda #<fname
	ldx #>fname
	jsr prints
	STR s_up2
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #15
	sta warn
	lda ibase
	cmp #ST_VALID
	beq @players
	lda #<s_wf_bad
	ldx #>s_wf_bad
	jsr warn_line
	bra @over
@players:
	lda tmpimg+6			; Total_Players of the file
	cmp #2
	beq @f2
	lda sel				; file: 1 player
	cmp #3
	bcc @over
	lda #<s_wf_12
	ldx #>s_wf_12
	jsr warn_line
	bra @over
@f2:	lda sel				; file: 2 players
	cmp #3
	bcs @over
	lda #<s_wf_21
	ldx #>s_wf_21
	jsr warn_line
@over:	ldx sel
	lda slotst,x
	beq @ask
	lda #<s_wf_over
	ldx #>s_wf_over
	jsr warn_line
@ask:	inc warn
	ldx warn
	ldy #1
	jsr gotoxy
	lda #C_WHITE
	jsr putc
	STR s_q_write
	jsr confirm
	bcc @write
	jmp msg_cancel
@write:	jmp do_write_verify

; write tmpimg to the selected slot, read it back, compare.  Draws the result.
do_write_verify:
lda #<tmpimg
	sta p0
	lda #>tmpimg
	sta p0+1
	lda sel
	jsr wr_slot
	bcs @werr
	lda sel
	jsr load_slot			; read it back
	lda sel
	jsr setimg
	lda #<tmpimg
	sta p1
	lda #>tmpimg
	sta p1+1
	ldy #0
	lda #2
	sta cnt
@v:	lda (p0),y
	cmp (p1),y
	bne @verr
	iny
	bne @v
	inc p0+1
	inc p1+1
	dec cnt
	bne @v
	lda sel
	jsr draw_slot
	jsr draw_panel
	lda #<m_written
	ldx #>m_written
	jmp show_msg
@werr:	lda sel
	jsr load_slot
	lda sel
	jsr draw_slot
	jsr draw_panel
	lda #<m_werr
	ldx #>m_werr
	jmp show_msg
@verr:	lda sel
	jsr draw_slot
	jsr draw_panel
	lda #<m_verr
	ldx #>m_verr
	jmp show_msg

; X: erase the selected slot (destroys its header, like the game does)
cmd_erase:
	ldx sel
	lda slotst,x
	cmp #ST_EMPTY
	bne @ask
	lda #<m_empty
	ldx #>m_empty
	jmp show_msg
@ask:	jsr clr_panel
	AT 13, 1
	lda #C_RED
	jsr putc
	STR s_er1
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #'?'
	jsr putc
	AT 14, 1
	STR s_er2
	AT 16, 1
	lda #C_WHITE
	jsr putc
	STR s_q_erase
	jsr confirm
	bcc @go
	jmp msg_cancel
@go:	lda #<ffs
	sta p0
	lda #>ffs
	sta p0+1
	lda sel
	jsr slot_addr
	lda #4
	sta cnt
	jsr ee_write
	bcs @fail
	lda sel
	jsr load_slot
	lda sel
	jsr draw_slot
	jsr draw_panel
	lda #<m_erased
	ldx #>m_erased
	jmp show_msg
@fail:	lda sel
	jsr load_slot
	lda sel
	jsr draw_slot
	jsr draw_panel
	lda #<m_werr
	ldx #>m_werr
	jmp show_msg


; ---------------------------------------------------------------------------
; editor (E) and advanced view (A)
; ---------------------------------------------------------------------------
; The editor works on a copy of the slot in tmpimg.  S writes it to the slot, F to a file.
T_NUM   = 0
T_ENUM  = 1
T_YN    = 2
T_SCORE = 3
T_ITEMS = 4
T_WORLD = 5
T_SPOT  = 6                     ; arrival spot on the warp island (world 9)
ED_ROWS = 7                     ; fields shown at once
N_FIELDS_1P = 16
N_FIELDS_2P = 24

; show a key code in the message line (unknown key pressed in the main loop)
show_key:
	pha
	lda #<s_key
	ldx #>s_key
	jsr show_msg
	pla
	jmp phex

; print A as two hex digits
phex:	pha
	lsr a
	lsr a
	lsr a
	lsr a
	jsr @nib
	pla
	and #$0F
@nib:	clc
	adc #'0'
	cmp #('9'+1)
	bcc @p
	adc #6
@p:	jmp putc

; tmpimg = copy of the selected slot
copy_to_tmp:
	lda sel
	jsr setimg
	lda #<tmpimg
	sta p1
	lda #>tmpimg
	sta p1+1
	ldy #0
	lda #2
	sta cnt
@l:	lda (p0),y
	sta (p1),y
	iny
	bne @l
	inc p0+1
	inc p1+1
	dec cnt
	bne @l
	rts

; checksum of tmpimg: byte 511 = sum of bytes 0..510
ed_cksum:
	lda tmpimg+6			; a 1 player game is always Mario's turn
	cmp #2
	bcs @sum
	stz tmpimg+4
@sum:	lda #<tmpimg
	sta p0
	lda #>tmpimg
	sta p0+1
	lda #0
	ldy #0
@1:	clc
	adc (p0),y
	iny
	bne @1
	inc p0+1
@2:	clc
	adc (p0),y
	iny
	cpy #255
	bne @2
	sta (p0),y
	rts

; p2 = tmpimg + offset of field X
set_p2:	clc
	lda foff_lo,x
	adc #<tmpimg
	sta p2
	lda foff_hi,x
	adc #>tmpimg
	sta p2+1
	rts

; --- one field --------------------------------------------------------------
; draw field fid (the cursor is already in place)
draw_field:
	ldx fid
	jsr set_p2
	lda #C_WHITE
	jsr putc
	ldx fid
	lda flab_lo,x
	pha
	lda flab_hi,x
	tax
	pla
	jsr prints
	lda #23
	clc
	adc pcolx
	jsr padto
	ldx fid
	lda ftype,x
	cmp #T_NUM
	bne @1
	lda (p2)
	jsr pdec3
	bra @chk
@1:	cmp #T_WORLD
	bne @2
	lda (p2)
	clc
	adc #1				; shown 1-based
	jsr pdec3
	bra @chk
@2:	cmp #T_ENUM
	bne @3
	jsr show_enum
	bra @chk
@3:	cmp #T_YN
	bne @4
	lda (p2)
	beq @no
	STR s_yes
	bra @chk
@no:	STR s_no
	bra @chk
@4:	cmp #T_SCORE
	bne @5
	jsr show_score
	bra @chk
@5:	cmp #T_SPOT
	bne @6
	jsr show_spot
	bra @end
@6:	STR s_enter
	bra @end
@chk:	jsr over_check
	bcc @end
	lda #C_RED
	jsr putc
	STR s_warn
@end:	lda #38
	clc
	adc pcolx
	jsr padto
	lda #RVS_OFF
	jsr putc
	lda #C_WHITE
	jmp putc

; name of the enum value (or ?n when it is not a known one)
show_enum:
	ldx fid
	lda fenum,x
	asl a
	tax
	lda enumtab,x
	sta p3
	lda enumtab+1,x
	sta p3+1
	ldx fid
	lda (p2)
	cmp fmax,x
	beq @ok
	bcs @unk
@ok:	asl a
	tay
	lda (p3),y
	pha
	iny
	lda (p3),y
	tax
	pla
	jmp prints
@unk:	pha
	lda #'?'
	jsr putc
	pla
	jmp pdec

; the score: 24 bit big endian value, the game shows it times 10
show_score:
	lda (p2)
	sta sc0
	ldy #1
	lda (p2),y
	sta sc1
	iny
	lda (p2),y
	sta sc2
	lda sc0
	ora sc1
	ora sc2
	sta t2				; 0 = the score is 0
	stz tmp2			; leading zero suppression
	ldx #7
@d:	ldy #0
@s:	sec
	lda sc2
	sbc p10l,x
	sta t1
	lda sc1
	sbc p10m,x
	pha
	lda sc0
	sbc p10h,x
	bcc @done			; went negative: that digit is finished
	sta sc0
	pla
	sta sc1
	lda t1
	sta sc2
	iny
	bra @s
@done:	pla				; (discard)
	cpy #0
	bne @pr
	lda tmp2
	bne @pr
	cpx #0
	bne @nx
@pr:	lda #1
	sta tmp2
	tya
	clc
	adc #'0'
	jsr putc
@nx:	dex
	bpl @d
	lda t2
	beq @z
	lda #'0'			; the score is always a multiple of 10
	jsr putc
@z:	rts

; carry set = the value is outside what the game normally holds
over_check:
	ldx fid
	lda ftype,x
	cmp #T_SCORE
	beq @sc
	lda (p2)
	cmp fmax,x
	beq @no
	bcs @yes
@no:	clc
	rts
@yes:	sec
	rts
@sc:	lda (p2)			; more than 999999 (x10)?
	cmp #$0F
	bcc @no
	bne @yes
	ldy #1
	lda (p2),y
	cmp #$42
	bcc @no
	bne @yes
	iny
	lda (p2),y
	cmp #$40
	bcc @no
	bra @yes

; change field fid: dsg (0 add / 1 sub), dstp (0 normal, 1 big, 2 fine)
chg_field:
	ldx fid
	jsr set_p2
	lda fid
	bne @gen
	lda tmpimg+6			; NEXT PLAYER: Mario only in a 1 player game, Mario/Luigi in 2 players
	cmp #2
	bcc @ret
	lda (p2)
	eor #1
	and #1
	sta (p2)
	rts
@gen:	ldx fid
	lda ftype,x
	cmp #T_SPOT
	bne @n1
	jmp chg_spot
@n1:	cmp #T_ITEMS
	beq @ret
	cmp #T_SCORE
	beq @score
	cmp #T_YN
	bne @num
	lda (p2)			; yes/no: toggle
	beq @on
	lda #0
	bra @st
@on:	lda #1
@st:	sta (p2)
@ret:	rts
@num:	ldx dstp
	lda stepnum,x
	sta tmp
	lda (p2)
	ldy dsg
	bne @sub
	clc
	adc tmp
	bcc @ok
	lda #255
	bra @ok
@sub:	sec
	sbc tmp
	bcs @ok
	lda #0
@ok:	ldx fid
	ldy ftype,x
	cpy #T_WORLD
	bne @cmp
	cmp #255			; keep the 1-based display below 256
	bne @cmp
	lda #254
@cmp:	cmp (p2)
	beq @ret
	sta (p2)
	ldx fid
	lda ftype,x
	cmp #T_WORLD
	bne @ret
	jmp reset_world			; another world: the old map state is meaningless
@score:	lda (p2)
	sta sc0
	ldy #1
	lda (p2),y
	sta sc1
	iny
	lda (p2),y
	sta sc2
	ldx dstp
	lda dsg
	bne @ssub
	clc
	lda sc2
	adc s24l,x
	sta sc2
	lda sc1
	adc s24m,x
	sta sc1
	lda sc0
	adc #0
	sta sc0
	bcc @sw
	lda #$FF
	sta sc0
	sta sc1
	sta sc2
	bra @sw
@ssub:	sec
	lda sc2
	sbc s24l,x
	sta sc2
	lda sc1
	sbc s24m,x
	sta sc1
	lda sc0
	sbc #0
	sta sc0
	bcs @sw
	stz sc0
	stz sc1
	stz sc2
@sw:	lda sc0
	sta (p2)
	lda sc1
	ldy #1
	sta (p2),y
	lda sc2
	iny
	sta (p2),y
	rts

; a new world: start position for both players, clean map.  Called after World_Num changed.
reset_world:
	jsr reset_completions
	lda tmpimg+5
	cmp #9
	bcc @w
	lda #0				; (not a world the game has: use World 1)
@w:	tax
	lda ws_y,x
	sta t1
	lda ws_x,x
	sta t2
	ldx #1				; player 1 then 0
@p:	lda t1
	sta tmpimg+208,x		; World_Map_Y
	sta tmpimg+214,x		; Map_Previous_Y
	lda t2
	sta tmpimg+212,x		; World_Map_X
	sta tmpimg+218,x		; Map_Previous_X
	lda #0
	sta tmpimg+210,x		; XHi
	sta tmpimg+216,x
	sta tmpimg+226,x		; scroll positions
	sta tmpimg+228,x
	sta tmpimg+230,x
	sta tmpimg+232,x
	lda #1
	sta tmpimg+234,x		; Map_Previous_Dir
	dex
	bpl @p
	stz tmpimg+236			; scroll of the current player
	stz tmpimg+237
	lda #<(tmpimg+238)		; map objects, their items and the airship belong to the old map
	sta p1
	lda #>(tmpimg+238)
	sta p1+1
	lda #0
	ldy #70
@o:	sta (p1),y
	dey
	bpl @o
	lda tmpimg+5
	cmp #8
	bne @done
	lda #1				; World 9: first spot of the warp island
	jsr set_spot
@done:	lda #<m_reset
	ldx #>m_reset
	jmp show_msg

; zero the completed levels of both players (tmpimg offsets 10..137)
reset_completions:
	lda #<(tmpimg+10)
	sta p1
	lda #>(tmpimg+10)
	sta p1+1
	lda #0
	ldy #127
@l:	sta (p1),y
	dey
	bpl @l
	rts


; --- warp island arrival spots (world 9) ----------------------------------------
; the three round tiles on the left of the warp zone map, where the warp wind drops the player
; spot 1: X $40 Y $50 (from worlds 1-3), 2: X $40 Y $70 (4-6), 3: X $80 Y $90 (7-9)
spot_of:				; A = spot of Mario's current Y (1-3), 0 = somewhere else
	lda tmpimg+208
	ldx #2
@l:	cmp spot_y,x
	beq @f
	dex
	bpl @l
	lda #0
	rts
@f:	txa
	clc
	adc #1
	rts

show_spot:
	jsr spot_of
	beq @none
	jmp pdec3
@none:	lda #'-'
	jmp putc

; A = spot 1..3: Mario (and the unused Luigi entry in a 1 player game), current and previous position
set_spot:
	tay
	dey
	lda spot_y,y
	sta t1
	lda spot_x,y
	sta t2
	ldx #1				; 1 player game: both entries (Luigi unused)
	lda tmpimg+6
	cmp #2
	bcc @p
	ldx #0				; 2 players: Luigi's position is never touched
@p:	lda t1
	sta tmpimg+208,x
	sta tmpimg+214,x
	lda t2
	sta tmpimg+212,x
	sta tmpimg+218,x
	lda #0
	sta tmpimg+210,x
	sta tmpimg+216,x
	dex
	bpl @p
	rts

chg_spot:
	lda tmpimg+5
	cmp #8				; only in World 9
	beq @ok
	lda #<m_spot
	ldx #>m_spot
	jmp show_msg
@ok:	jsr spot_of
	ldx dsg
	bne @dn
	cmp #3
	bcs @d
	adc #1				; (carry clear)
	bra @st
@dn:	cmp #2
	bcc @one
	sbc #1				; (carry set)
	bra @st
@one:	lda #1
	bra @st
@st:	jmp set_spot
@d:	rts

; --- the editor window ------------------------------------------------------
cmd_edit:
	ldx sel
	lda slotst,x
	cmp #ST_VALID
	beq @go
	lda #<m_noedit
	ldx #>m_noedit
	jmp show_msg
@go:	jsr copy_to_tmp
	stz esel
	stz etop
	lda #N_FIELDS_1P
	sta fcnt
	lda tmpimg+6			; two players: Luigi's fields too
	cmp #2
	bne @draw
	lda #N_FIELDS_2P
	sta fcnt
@draw:	jsr draw_edit
@key:	jsr getkey
	cmp #K_UP
	bne @k1
	lda esel
	beq @key
	dec esel
	jsr escroll
	bra @draw
@k1:	cmp #K_DOWN
	bne @k2
	lda esel
	clc
	adc #1
	cmp fcnt
	bcs @key
	sta esel
	jsr escroll
	bra @draw
@k2:	jsr ed_decode			; arrows, + - = . ,  change the value
	bcs @chg
	cmp #K_CR
	beq @enter
	cmp #'S'
	beq @save
	cmp #'F'
	beq @file
	cmp #'A'
	beq @adv
	cmp #K_STOP
	beq @cancel
	jmp @key
@enter:	stz dsg				; Enter opens the item list, toggles yes/no fields, nothing else
	stz dstp
	ldx esel
	lda ftype,x
	cmp #T_YN
	beq @chg
	cmp #T_ITEMS
	beq @items
	jmp @key
@items:	lda esel
	sta fid
	jsr edit_items
	jmp @draw
@chg:	lda esel
	sta fid
	jsr chg_field
	jmp @draw
@save:	jsr ed_cksum
	jmp do_write_verify		; writes the slot, verifies, redraws the summary
@file:	jsr ed_cksum
	lda #1
	sta fsrc
	jsr down_name
	stz fsrc
	jmp @draw
@adv:	jsr adv_show
	jmp @draw
@cancel:
	jmp msg_cancel

; A = key.  carry set = a change key (dsg / dstp set); A is kept
ed_decode:
	ldx #10
@l:	cmp ck_key,x
	beq @f
	dex
	bpl @l
	clc
	rts
@f:	pha
	lda ck_sg,x
	sta dsg
	lda ck_st,x
	sta dstp
	pla
	sec
	rts

; keep esel inside the window of ED_ROWS fields
escroll:
	lda esel
	cmp etop
	bcs @a
	sta etop
	rts
@a:	sec
	sbc etop
	cmp #ED_ROWS
	bcc @d
	lda esel
	sec
	sbc #(ED_ROWS-1)
	sta etop
@d:	rts

draw_edit:
	jsr clr_panel
	AT 12, 1
	lda #C_YELLOW
	jsr putc
	STR s_ed_t
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #C_WHITE
	jsr putc
	stz cnt
@r:	lda etop
	clc
	adc cnt
	cmp fcnt
	bcs @nx
	sta fid
	lda #13
	clc
	adc cnt
	tax
	ldy #1
	jsr gotoxy
	lda fid
	cmp esel
	bne @n
	lda #RVS_ON
	jsr putc
@n:	jsr draw_field
@nx:	inc cnt
	lda cnt
	cmp #ED_ROWS
	bne @r
	AT 20, 1
	STR s_ed_h1
	AT 21, 1
	STR s_ed_h2
	rts

; --- inventory: 2 rows of 14 slots -------------------------------------------
edit_items:
	ldx fid
	jsr set_p2
	stz idx
@draw:	jsr draw_items
@key:	jsr getkey
	cmp #K_LEFT
	bne @1
	lda idx
	beq @key
	dec idx
	bra @draw
@1:	cmp #K_RIGHT
	bne @2
	lda idx
	cmp #27
	bcs @key
	inc idx
	bra @draw
@2:	cmp #K_UP
	bne @3
	lda idx
	cmp #14
	bcc @key
	sec
	sbc #14
	sta idx
	bra @draw
@3:	cmp #K_DOWN
	bne @4
	lda idx
	cmp #14
	bcs @key
	clc
	adc #14
	sta idx
	bra @draw
@4:	cmp #'+'
	beq @inc
	cmp #'='
	beq @inc
	cmp #'.'
	beq @inc
	cmp #'-'
	beq @dec
	cmp #','
	beq @dec
	cmp #K_CR
	beq @out
	cmp #K_STOP
	bne @key
@out:	rts
@inc:	ldy idx
	lda (p2),y
	cmp #13				; only the 13 real items (1-13) can be held
	bcs @key
	clc
	adc #1
	sta (p2),y
	bra @draw
@dec:	ldy idx
	lda (p2),y
	beq @key
	cmp #14
	bcc @dok
	lda #14				; an invalid value comes back to the last real item
@dok:	sec
	sbc #1
	sta (p2),y
	jmp @draw

draw_items:
	jsr clr_panel
	AT 12, 1
	lda #C_YELLOW
	jsr putc
	ldx fid
	lda flab_lo,x
	pha
	lda flab_hi,x
	tax
	pla
	jsr prints
	lda #C_WHITE
	jsr putc
	stz cnt
@s:	lda cnt				; row 14 for slots 0-13, row 16 for 14-27
	cmp #14
	bcc @r1
	sbc #14
	asl a
	adc #2
	tay
	ldx #16
	bra @pos
@r1:	asl a
	adc #2
	tay
	ldx #14
@pos:	jsr gotoxy
	lda cnt
	cmp idx
	bne @nh
	lda #RVS_ON
	jsr putc
@nh:	ldy cnt
	lda (p2),y
	beq @empty
	cmp #14
	bcc @ok
	lda #14
@ok:	tax
	lda itm_col,x
	jsr putc
	lda itm_chr,x
	bra @pr
@empty:	lda #C_GRAY
	jsr putc
	lda #'.'
@pr:	jsr putc
	lda #RVS_OFF
	jsr putc
	lda #C_WHITE
	jsr putc
	inc cnt
	lda cnt
	cmp #28
	bne @s
	; the selected slot: number and name
	AT 18, 1
	STR s_slot
	lda idx
	clc
	adc #1
	jsr pdec
	lda #':'
	jsr putc
	lda #' '
	jsr putc
	ldy idx
	lda (p2),y
	cmp #14
	bcs @unk
	asl a
	tay
	lda itemnames,y
	pha
	iny
	lda itemnames,y
	tax
	pla
	jsr prints
	bra @hint
@unk:	pha
	lda #C_RED
	jsr putc
	STR s_unkitem
	pla
	jsr pdec
	lda #C_WHITE
	jsr putc
@hint:	AT 21, 1
	STR s_it_h
	rts


; --- advanced view: raw values of what is not editable ---------------------------
cmd_adv:
	ldx sel
	lda slotst,x
	cmp #ST_VALID
	beq @go
	lda #<m_noedit
	ldx #>m_noedit
	jmp show_msg
@go:	jsr copy_to_tmp
	jsr adv_show
	jmp draw_panel

adv_show:
	jsr clr_panel
	AT 12, 1
	lda #C_YELLOW
	jsr putc
	STR s_adv_t
	lda sel
	clc
	adc #'1'
	jsr putc
	lda #C_WHITE
	jsr putc
	stz cnt
@r:	lda #13
	clc
	adc cnt
	tax
	ldy #1
	jsr gotoxy
	ldx cnt
	lda advlab_lo,x
	pha
	lda advlab_hi,x
	tax
	pla
	jsr prints
	lda #17
	clc
	adc pcolx
	jsr padto
	ldx cnt
	clc
	lda advoff_lo,x
	adc #<tmpimg
	sta p2
	lda advoff_hi,x
	adc #>tmpimg
	sta p2+1
	lda advcnt,x
	sta t1
	ldy #0
@b:	lda (p2),y
	jsr phex
	lda #' '
	jsr putc
	iny
	cpy t1
	bne @b
	inc cnt
	lda cnt
	cmp #7
	bne @r
	; completed map cells (bits set in each player's map progress)
	AT 20, 1
	STR s_adv_done
	lda #<(tmpimg+10)
	sta p2
	lda #>(tmpimg+10)
	sta p2+1
	jsr popcnt
	jsr pdec3
	lda #' '
	jsr putc
	STR s_luigi_l
	lda #<(tmpimg+74)
	sta p2
	lda #>(tmpimg+74)
	sta p2+1
	jsr popcnt
	jsr pdec3
	AT 21, 1
	STR s_adv_h
	jsr getkey
	rts

; number of bits set in the 64 bytes at p2 (Mario's / Luigi's map progress), saturates at 255
popcnt:	stz t2
	ldy #0
@b:	lda (p2),y
@l:	beq @nx
	lsr a
	bcc @l
	inc t2
	bne @l
	dec t2				; (saturate)
	bra @l
@nx:	iny
	cpy #64
	bne @b
	lda t2
	rts


; why is this slot not valid: header bytes and checksum
diag_slot:
	lda sel
	jsr setimg
	AT 16, 1
	lda #C_LGRAY
	jsr putc
	STR s_hdr
	ldy #0
@h:	lda (p0),y
	jsr phex
	lda #' '
	jsr putc
	iny
	cpy #8
	bne @h
	ldx sel
	lda slotst,x
	cmp #ST_CORRUPT
	bne @d
	AT 17, 1
	STR s_sum
	lda #0				; sum of bytes 0..510 and byte 511
	ldy #0
@s1:	clc
	adc (p0),y
	iny
	bne @s1
	inc p0+1
@s2:	clc
	adc (p0),y
	iny
	cpy #255
	bne @s2
	pha
	lda (p0),y
	sta t1
	pla
	jsr phex
	STR s_stored
	lda t1
	jsr phex
@d:	lda #C_WHITE
	jmp putc

; ---------------------------------------------------------------------------
; data
; ---------------------------------------------------------------------------
.segment "RODATA"

ffs:        .byte $FF, $FF, $FF, $FF

s_ext:      .byte ".M3S", 0
s_sw:       .byte ",S,W", 0
s_slotname: .byte "SLOT", 0
s_dirname:  .byte "$:*.M3S"             ; 7 characters, no terminator needed

s_title:    .byte C_YELLOW, "SMB3+ SAVE TOOL", C_WHITE, 0
s_1p:       .byte C_CYAN, "1 PLAYER", C_WHITE, 0
s_2p:       .byte C_CYAN, "2 PLAYERS", C_WHITE, 0
s_help1:    .byte C_LGRAY, "UP/DOWN OR 1-6: CHOOSE A SLOT", C_WHITE, 0
s_help2:    .byte C_LGRAY, "D DOWNLOAD  U UPLOAD  X ERASE", C_WHITE, 0
s_help3:    .byte C_LGRAY, "E EDIT  R RELOAD  A ADVANCED  Q QUIT", C_WHITE, 0

s_noee1:    .byte C_RED, "NO EEPROM FOUND.", C_WHITE, 0
s_noee2:    .byte "THIS CARTRIDGE HAS NO SAVE MEMORY.", 0
s_anykey:   .byte C_LGRAY, "PRESS A KEY TO EXIT", C_WHITE, 0

s_slot:     .byte "SLOT ", 0
s_world:    .byte "WORLD ", 0
s_g1:       .byte C_LGRAY, "1 PLAYER GAME", C_WHITE, 0
s_g2:       .byte C_LGRAY, "2 PLAYER GAME", C_WHITE, 0
s_mario:    .byte C_RED, "MARIO ", C_WHITE, 0
s_luigi:    .byte C_GREEN, "LUIGI ", C_WHITE, 0
s_lives:    .byte " LIVES ", 0
s_coins:    .byte "  COINS ", 0
s_next:     .byte "  <", 0
s_cards:    .byte "  CARDS ", 0

; texts for the slots that hold no usable game
t_empty:    .byte C_LGRAY, "- EMPTY -", 0
t_none:     .byte 0
t_corrupt:  .byte C_RED, "CORRUPT DATA", 0
t_other:    .byte C_ORANGE, "OTHER VERSION", 0
t_unknown:  .byte C_ORANGE, "UNKNOWN DATA", 0
t_error:    .byte C_RED, "READ ERROR", 0
stxt_lo:    .byte <t_empty, <t_none, <t_corrupt, <t_other, <t_unknown, <t_error
stxt_hi:    .byte >t_empty, >t_none, >t_corrupt, >t_other, >t_unknown, >t_error

; inventory: 1 mushroom, 2 flower, 3 leaf, 4 frog, 5 tanooki, 6 hammer suit, 7 cloud,
;            8 P-wing, 9 star, 10 anchor, 11 hammer, 12 whistle, 13 music box
itm_chr:    .byte ' ', 'M', 'F', 'L', 'R', 'T', 'H', 'C', 'P', 'S', 'A', 'K', 'W', 'B', '?'
itm_col:    .byte C_WHITE, C_RED, C_ORANGE, C_LRED, C_GREEN, C_BROWN, C_LGRAY, C_WHITE
            .byte C_YELLOW, C_YELLOW, C_LGRAY, C_LGRAY, C_CYAN, C_PURPLE, C_WHITE
; cards: 0 none, 1 mushroom, 2 flower, 3 star
card_chr:   .byte '-', 'M', 'F', 'S', '?'
card_col:   .byte C_GRAY, C_RED, C_ORANGE, C_YELLOW, C_WHITE

; dialogs
s_pn1:      .byte "DOWNLOAD SLOT ", 0
s_pn2:      .byte C_LGRAY, "ENTER = OK     ESC = CANCEL", C_WHITE, 0
s_pn3:      .byte C_LGRAY, "LETTERS, DIGITS AND -  (.M3S IS ADDED)", C_WHITE, 0
s_pn4:      .byte "FILE NAME: ", 0
s_up_t:     .byte "UPLOAD TO SLOT ", 0
s_up_h:     .byte "UP/DOWN  ENTER = OK  ESC = CANCEL", 0
s_up1:      .byte "WRITE ", 0
s_up2:      .byte C_WHITE, " TO SLOT ", 0
s_w_notvalid: .byte C_ORANGE, "THIS SLOT IS NOT A VALID SAVE.", C_WHITE, 0
s_q_dl:     .byte "DOWNLOAD IT ANYWAY?  Y / N", 0
s_w_exists: .byte C_ORANGE, "THIS FILE ALREADY EXISTS.", C_WHITE, 0
s_q_over:   .byte "REPLACE IT?  Y / N", 0
s_wf_bad:   .byte C_RED, "WARNING: NOT A VALID SMB3+ SAVE", C_WHITE, 0
s_wf_12:    .byte C_ORANGE, "WARNING: 1 PLAYER FILE, 2 PLAYER SLOT", C_WHITE, 0
s_wf_21:    .byte C_ORANGE, "WARNING: 2 PLAYER FILE, 1 PLAYER SLOT", C_WHITE, 0
s_wf_over:  .byte C_ORANGE, "THE SAVE IN THE SLOT IS REPLACED", C_WHITE, 0
s_q_write:  .byte "WRITE IT?  Y / N", 0
s_er1:      .byte "ERASE SLOT ", 0
s_er2:      .byte C_ORANGE, "THIS CANNOT BE UNDONE.", C_WHITE, 0
s_q_erase:  .byte "ERASE IT?  Y / N", 0

; messages (colour first)
m_cancel:   .byte C_LGRAY, "CANCELLED", 0
m_empty:    .byte C_ORANGE, "THE SLOT IS EMPTY", 0
m_rderr:    .byte C_RED, "THE SLOT COULD NOT BE READ", 0
m_saved:    .byte C_GREEN, "SAVED: ", 0
m_nofiles:  .byte C_ORANGE, "NO .M3S FILE IN THIS FOLDER", 0
m_direrr:   .byte C_RED, "CANNOT READ THE FOLDER", 0
m_size:     .byte C_RED, "NOT A SAVE FILE (SIZE IS NOT 512)", 0
m_io:       .byte C_RED, "ERROR WHILE READING THE FILE", 0
m_dos:      .byte C_RED, "DISK ERROR ", 0
m_written:  .byte C_GREEN, "WRITTEN AND VERIFIED", 0
m_werr:     .byte C_RED, "EEPROM WRITE FAILED", 0
m_verr:     .byte C_RED, "VERIFY FAILED - WRITE AGAIN", 0
m_erased:   .byte C_GREEN, "SLOT ERASED", 0

; --- editor data ---------------------------------------------------------------
; field table: 0-6 general, 7-14 Mario, 15-22 Luigi (only for 2 player games)
ftype:  .byte T_ENUM, T_WORLD, T_YN, T_YN, T_YN, T_YN, T_YN, T_SPOT
        .byte T_ENUM, T_NUM, T_NUM, T_SCORE, T_ENUM, T_ENUM, T_ENUM, T_ITEMS
        .byte T_ENUM, T_NUM, T_NUM, T_SCORE, T_ENUM, T_ENUM, T_ENUM, T_ITEMS
foff_lo: .byte <4, <5, <220, <221, <222, <223, <309, <208
        .byte <224, <8, <172, <169, <166, <167, <168, <138
        .byte <225, <9, <207, <204, <201, <202, <203, <173
foff_hi: .byte >4, >5, >220, >221, >222, >223, >309, >208
        .byte >224, >8, >172, >169, >166, >167, >168, >138
        .byte >225, >9, >207, >204, >201, >202, >203, >173
; highest value the game normally uses (more gives a warning, but is allowed)
fmax:   .byte 1, 8, 1, 1, 1, 1, 1, 3
        .byte 9, 99, 99, 0, 3, 3, 3, 0
        .byte 9, 99, 99, 0, 3, 3, 3, 0
fenum:  .byte 0, 0, 0, 0, 0, 0, 0, 0
        .byte 1, 0, 0, 0, 2, 2, 2, 0
        .byte 1, 0, 0, 0, 2, 2, 2, 0
flab_lo: .byte <f_next, <f_world, <f_whistle, <f_anchor, <f_white, <f_coinship, <f_bigq, <f_spot
        .byte <f_mpow, <f_mlives, <f_mcoins, <f_mscore, <f_mc1, <f_mc2, <f_mc3, <f_mitems
        .byte <f_lpow, <f_llives, <f_lcoins, <f_lscore, <f_lc1, <f_lc2, <f_lc3, <f_litems
flab_hi: .byte >f_next, >f_world, >f_whistle, >f_anchor, >f_white, >f_coinship, >f_bigq, >f_spot
        .byte >f_mpow, >f_mlives, >f_mcoins, >f_mscore, >f_mc1, >f_mc2, >f_mc3, >f_mitems
        .byte >f_lpow, >f_llives, >f_lcoins, >f_lscore, >f_lc1, >f_lc2, >f_lc3, >f_litems

f_next:    .byte "NEXT PLAYER", 0
f_world:   .byte "WORLD", 0
f_whistle: .byte "GOT 1-3 WARP WHISTLE", 0
f_anchor:  .byte "ANCHOR SET", 0
f_white:   .byte "WHITE HOUSE EARNED", 0
f_coinship: .byte "COIN SHIP EARNED", 0
f_bigq:    .byte "BIG ? BLOCK OPENED", 0
f_spot:    .byte "WARP SPOT (WORLD 9)", 0
m_spot:    .byte C_ORANGE, "ONLY WHEN THE WORLD IS 9", 0
spot_y:    .byte $50, $70, $90
spot_x:    .byte $40, $40, $80
f_mpow:    .byte "MARIO MAP POWER-UP", 0
f_mlives:  .byte "MARIO LIVES", 0
f_mcoins:  .byte "MARIO COINS", 0
f_mscore:  .byte "MARIO SCORE", 0
f_mc1:     .byte "MARIO CARD 1", 0
f_mc2:     .byte "MARIO CARD 2", 0
f_mc3:     .byte "MARIO CARD 3", 0
f_mitems:  .byte "MARIO ITEMS", 0
f_lpow:    .byte "LUIGI MAP POWER-UP", 0
f_llives:  .byte "LUIGI LIVES", 0
f_lcoins:  .byte "LUIGI COINS", 0
f_lscore:  .byte "LUIGI SCORE", 0
f_lc1:     .byte "LUIGI CARD 1", 0
f_lc2:     .byte "LUIGI CARD 2", 0
f_lc3:     .byte "LUIGI CARD 3", 0
f_litems:  .byte "LUIGI ITEMS", 0

enumtab: .word en_np, en_pow, en_card
en_np:   .word n_mario, n_luigi
en_pow:  .word n_small, n_big, n_fire, n_leaf, n_frog, n_tanooki, n_hammer, n_cloud, n_pwing, n_star
en_card: .word n_none, n_mush, n_flower, n_star
n_mario: .byte "MARIO", 0
n_luigi: .byte "LUIGI", 0
n_small: .byte "SMALL", 0
n_big:   .byte "BIG", 0
n_fire:  .byte "FIRE", 0
n_leaf:  .byte "LEAF", 0
n_frog:  .byte "FROG", 0
n_tanooki: .byte "TANOOKI", 0
n_hammer: .byte "HAMMER", 0
n_cloud: .byte "CLOUD", 0
n_pwing: .byte "P-WING", 0
n_star:  .byte "STAR", 0
n_none:  .byte "NONE", 0
n_mush:  .byte "MUSHROOM", 0
n_flower: .byte "FLOWER", 0

itemnames: .word i_0, i_1, i_2, i_3, i_4, i_5, i_6, i_7, i_8, i_9, i_10, i_11, i_12, i_13
i_0:  .byte "EMPTY", 0
i_1:  .byte "MUSHROOM", 0
i_2:  .byte "FIRE FLOWER", 0
i_3:  .byte "LEAF", 0
i_4:  .byte "FROG SUIT", 0
i_5:  .byte "TANOOKI SUIT", 0
i_6:  .byte "HAMMER SUIT", 0
i_7:  .byte "JUGEM'S CLOUD", 0
i_8:  .byte "P-WING", 0
i_9:  .byte "STARMAN", 0
i_10: .byte "ANCHOR", 0
i_11: .byte "HAMMER", 0
i_12: .byte "WARP WHISTLE", 0
i_13: .byte "MUSIC BOX", 0

; change keys: right left + = - ] [ ; : . ,
ck_key:  .byte K_RIGHT, K_LEFT, '+', '=', '-', ']', '[', ';', ':', '.', ','
ck_sg:   .byte 0, 1, 0, 0, 1, 0, 1, 0, 1, 0, 1
ck_st:   .byte 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2
stepnum: .byte 1, 10, 1
s24l:    .byte $64, $10, $01             ; score steps (stored value): 100, 10000, 1
s24m:    .byte $00, $27, $00
; powers of ten 1 .. 10^7 as 24 bit numbers
p10l:    .byte $01, $0A, $64, $E8, $10, $A0, $40, $80
p10m:    .byte $00, $00, $00, $03, $27, $86, $42, $96
p10h:    .byte $00, $00, $00, $00, $00, $01, $0F, $98

; advanced view rows
advlab_lo: .byte <a_pos, <a_prev, <a_scroll, <a_dir, <a_air, <a_nsp, <a_nsn
advlab_hi: .byte >a_pos, >a_prev, >a_scroll, >a_dir, >a_air, >a_nsp, >a_nsn
advoff_lo: .byte <208, <214, <226, <234, <307, <310, <330
advoff_hi: .byte >208, >214, >226, >234, >307, >310, >330
advcnt:  .byte 6, 6, 8, 4, 2, 2, 3
a_pos:   .byte "MAP POSITION", 0
a_prev:  .byte "PREVIOUS POS.", 0
a_scroll: .byte "SCROLL", 0
a_dir:   .byte "LAST DIR/SCROLL", 0
a_air:   .byte "AIRSHIP", 0
a_nsp:   .byte "N-SPADE", 0
a_nsn:   .byte "N-SPADE NEXT", 0

s_ed_t:    .byte "EDIT SLOT ", 0
s_ed_h1:   .byte C_LGRAY, "ARROWS + - 1   ; ] +10   : [ -10", C_WHITE, 0
s_ed_h2:   .byte C_LGRAY, "S SLOT F FILE A ADV ESC  ", C_RED, "!", C_LGRAY, " = ODD", C_WHITE, 0
s_yes:     .byte "YES", 0
s_no:      .byte "NO", 0
s_enter:   .byte C_LGRAY, "(ENTER)", C_WHITE, 0
s_warn:    .byte " !", 0
s_key:     .byte C_LGRAY, "KEY CODE $", 0
s_unkitem: .byte "UNKNOWN ", 0
s_it_h:    .byte C_LGRAY, "ARROWS MOVE  + - CHANGE  ESC BACK", C_WHITE, 0
s_adv_t:   .byte "ADVANCED (HEX) SLOT ", 0
s_adv_h:   .byte C_LGRAY, "ANY KEY = BACK", C_WHITE, 0
s_adv_done: .byte "MAP CLEARS: MARIO ", 0
s_luigi_l: .byte "LUIGI ", 0
s_hdr:     .byte "HEADER ", 0
s_sum:     .byte "SUM ", 0
s_stored:  .byte "  STORED ", 0
m_noedit:  .byte C_ORANGE, "ONLY A VALID SAVE CAN BE OPENED", 0
m_reset:   .byte C_ORANGE, "NEW WORLD: START POSITION, MAP CLEARED", 0
ws_y:      .byte $40, $A0, $A0, $40, $80, $60, $30, $50, $50   ; Map_Y_Starts of the game, worlds 1-8; World 9 = warp island arrival
ws_x:      .byte $20, $20, $20, $20, $20, $20, $20, $20, $40   ; start X is always $20; World 9 = warp island arrival
