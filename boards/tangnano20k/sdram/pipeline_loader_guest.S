/* Intent: the four-instruction guest that the boot-ROM loader cases of the pipeline RTL check
   upload and start: it prints one 'L' and stops. check_pipeline_rtl.sol copies this file to its output folder as program.S,
   with MUL_LOW, MUL_HIGH and MUL_UNSIGNED_HIGH replaced by the products it works out. */
    .section .text.entry,"ax",@progbits
    .globl _start
_start:
    lui t0,0x10000
    li t1,76
    sb t1,0(t0)
    ebreak
