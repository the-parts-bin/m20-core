// Boot ROM entry (the reset vector, 0): the stack in SDRAM, cache sets
// 112-127 (see bootrom.c), then main().

.section .text.start
.global _start
_start:
    li   t0, 0x410000   // UART_DATA: a '*' before anything touches SDRAM
    li   t1, '*'
    sw   t1, 0(t0)
    li   sp, 0x802000
    call main
1:  j    1b
