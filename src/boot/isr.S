/* Katana early-exception entry stubs, descriptor-table loaders, and test
 * triggers. All code follows the System V x86-64 ABI. */

.section .text

/* Must match FastSyscallMarker in src/fastsyscall.nim and the tag written by
 * src/boot/fastsyscall.S. */
.equ FastSyscallMarker, 0x4B4154414E414653

/* --- GDT/TSS/IDT load helpers ------------------------------------------- */

/* void katana_load_gdt(const void *gdtr) ----- */
.global katana_load_gdt
.type katana_load_gdt, @function
katana_load_gdt:
    lgdt (%rdi)
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movw %ax, %fs
    movw %ax, %gs
    pushq $0x08
    leaq .Lgdt_loaded(%rip), %rax
    pushq %rax
    lretq
.Lgdt_loaded:
    ret
.size katana_load_gdt, .-katana_load_gdt

/* void katana_load_tss(uint16_t selector) ----- */
.global katana_load_tss
.type katana_load_tss, @function
katana_load_tss:
    movl %edi, %eax
    ltr %ax
    ret
.size katana_load_tss, .-katana_load_tss

/* void katana_load_idt(const void *idtr) ----- */
.global katana_load_idt
.type katana_load_idt, @function
katana_load_idt:
    lidt (%rdi)
    ret
.size katana_load_idt, .-katana_load_idt

/* uint64_t katana_read_cr2(void) ----- */
.global katana_read_cr2
.type katana_read_cr2, @function
katana_read_cr2:
    movq %cr2, %rax
    ret
.size katana_read_cr2, .-katana_read_cr2

/* --- Test triggers ------------------------------------------------------ */

/* uint64_t katana_test_breakpoint(void)
 * Load known values into every caller-saved GPR, trigger int3, and return 1
 * only if the handler restored every one of them across iretq. */
.global katana_test_breakpoint
.type katana_test_breakpoint, @function
katana_test_breakpoint:
    movl $0x11223344, %eax
    movl $0x22334455, %ecx
    movl $0x33445566, %edx
    movl $0x44556677, %esi
    movl $0x55667788, %edi
    movl $0x66778899, %r8d
    movl $0x778899aa, %r9d
    movl $0x12345678, %r10d
    movl $0x23456789, %r11d
    int3
    cmpq $0x11223344, %rax
    jne .Lbreakpoint_bad
    cmpq $0x22334455, %rcx
    jne .Lbreakpoint_bad
    cmpq $0x33445566, %rdx
    jne .Lbreakpoint_bad
    cmpq $0x44556677, %rsi
    jne .Lbreakpoint_bad
    cmpq $0x55667788, %rdi
    jne .Lbreakpoint_bad
    cmpq $0x66778899, %r8
    jne .Lbreakpoint_bad
    cmpq $0x778899aa, %r9
    jne .Lbreakpoint_bad
    cmpq $0x12345678, %r10
    jne .Lbreakpoint_bad
    cmpq $0x23456789, %r11
    jne .Lbreakpoint_bad
    movl $1, %eax
    ret
.Lbreakpoint_bad:
    xorl %eax, %eax
    ret
.size katana_test_breakpoint, .-katana_test_breakpoint

/* void katana_test_ud2(void) ----- */
.global katana_test_ud2
.type katana_test_ud2, @function
katana_test_ud2:
    ud2
    ret
.size katana_test_ud2, .-katana_test_ud2

/* void katana_test_divide_error(void) ----- */
.global katana_test_divide_error
.type katana_test_divide_error, @function
katana_test_divide_error:
    xorl %ecx, %ecx
    xorl %eax, %eax
    xorl %edx, %edx
    divl %ecx
    ret
.size katana_test_divide_error, .-katana_test_divide_error

/* void katana_test_gp(void) ----- */
.global katana_test_gp
.type katana_test_gp, @function
katana_test_gp:
    int $0x80
    ret
.size katana_test_gp, .-katana_test_gp

/* void katana_test_pf(void) ----- */
.global katana_test_pf
.type katana_test_pf, @function
katana_test_pf:
    movl $0xdead0000, %eax
    movq (%rax), %rax
    ret
.size katana_test_pf, .-katana_test_pf

/* --- Exception stubs ---------------------------------------------------- */

.macro ISR_NOERR num
.global katana_isr_\num
.type katana_isr_\num, @function
katana_isr_\num:
    pushq $0
    pushq $\num
    jmp katana_isr_common
.size katana_isr_\num, .-katana_isr_\num
.endm

.macro ISR_ERR num
.global katana_isr_\num
.type katana_isr_\num, @function
katana_isr_\num:
    pushq $\num
    jmp katana_isr_common
.size katana_isr_\num, .-katana_isr_\num
.endm

ISR_NOERR 0
ISR_NOERR 1
ISR_NOERR 2
ISR_NOERR 3
ISR_NOERR 4
ISR_NOERR 5
ISR_NOERR 6
ISR_NOERR 7
ISR_ERR   8
ISR_NOERR 9
ISR_ERR   10
ISR_ERR   11
ISR_ERR   12
ISR_ERR   13
ISR_ERR   14
ISR_NOERR 15
ISR_NOERR 16
ISR_ERR   17
ISR_NOERR 18
ISR_NOERR 19
ISR_NOERR 20
ISR_ERR   21
ISR_NOERR 22
ISR_NOERR 23
ISR_NOERR 24
ISR_NOERR 25
ISR_NOERR 26
ISR_NOERR 27
ISR_NOERR 28
ISR_ERR   29
ISR_ERR   30
ISR_NOERR 31

/* External-vector stubs (LAPIC timer, IPI, spurious, and fail-closed
 * unregistered vectors) use the same normalized frame as CPU exceptions. */
ISR_NOERR 32
ISR_NOERR 33
ISR_NOERR 34
ISR_NOERR 35
ISR_NOERR 36
ISR_NOERR 37
ISR_NOERR 38
ISR_NOERR 39
ISR_NOERR 40
ISR_NOERR 41
ISR_NOERR 42
ISR_NOERR 43
ISR_NOERR 44
ISR_NOERR 45
ISR_NOERR 46
ISR_NOERR 47
ISR_NOERR 48
ISR_NOERR 49
ISR_NOERR 50
ISR_NOERR 51
ISR_NOERR 52
ISR_NOERR 53
ISR_NOERR 54
ISR_NOERR 55
ISR_NOERR 56
ISR_NOERR 57
ISR_NOERR 58
ISR_NOERR 59
ISR_NOERR 60
ISR_NOERR 61
ISR_NOERR 62
ISR_NOERR 63
ISR_NOERR 64
ISR_NOERR 65
ISR_NOERR 66
ISR_NOERR 67
ISR_NOERR 68
ISR_NOERR 69
ISR_NOERR 70
ISR_NOERR 71
ISR_NOERR 72
ISR_NOERR 73
ISR_NOERR 74
ISR_NOERR 75
ISR_NOERR 76
ISR_NOERR 77
ISR_NOERR 78
ISR_NOERR 79
ISR_NOERR 80
ISR_NOERR 81
ISR_NOERR 82
ISR_NOERR 83
ISR_NOERR 84
ISR_NOERR 85
ISR_NOERR 86
ISR_NOERR 87
ISR_NOERR 88
ISR_NOERR 89
ISR_NOERR 90
ISR_NOERR 91
ISR_NOERR 92
ISR_NOERR 93
ISR_NOERR 94
ISR_NOERR 95
ISR_NOERR 96
ISR_NOERR 97
ISR_NOERR 98
ISR_NOERR 99
ISR_NOERR 100
ISR_NOERR 101
ISR_NOERR 102
ISR_NOERR 103
ISR_NOERR 104
ISR_NOERR 105
ISR_NOERR 106
ISR_NOERR 107
ISR_NOERR 108
ISR_NOERR 109
ISR_NOERR 110
ISR_NOERR 111
ISR_NOERR 112
ISR_NOERR 113
ISR_NOERR 114
ISR_NOERR 115
ISR_NOERR 116
ISR_NOERR 117
ISR_NOERR 118
ISR_NOERR 119
ISR_NOERR 120
ISR_NOERR 121
ISR_NOERR 122
ISR_NOERR 123
ISR_NOERR 124
ISR_NOERR 125
ISR_NOERR 126
ISR_NOERR 127
ISR_NOERR 128
ISR_NOERR 129
ISR_NOERR 130
ISR_NOERR 131
ISR_NOERR 132
ISR_NOERR 133
ISR_NOERR 134
ISR_NOERR 135
ISR_NOERR 136
ISR_NOERR 137
ISR_NOERR 138
ISR_NOERR 139
ISR_NOERR 140
ISR_NOERR 141
ISR_NOERR 142
ISR_NOERR 143
ISR_NOERR 144
ISR_NOERR 145
ISR_NOERR 146
ISR_NOERR 147
ISR_NOERR 148
ISR_NOERR 149
ISR_NOERR 150
ISR_NOERR 151
ISR_NOERR 152
ISR_NOERR 153
ISR_NOERR 154
ISR_NOERR 155
ISR_NOERR 156
ISR_NOERR 157
ISR_NOERR 158
ISR_NOERR 159
ISR_NOERR 160
ISR_NOERR 161
ISR_NOERR 162
ISR_NOERR 163
ISR_NOERR 164
ISR_NOERR 165
ISR_NOERR 166
ISR_NOERR 167
ISR_NOERR 168
ISR_NOERR 169
ISR_NOERR 170
ISR_NOERR 171
ISR_NOERR 172
ISR_NOERR 173
ISR_NOERR 174
ISR_NOERR 175
ISR_NOERR 176
ISR_NOERR 177
ISR_NOERR 178
ISR_NOERR 179
ISR_NOERR 180
ISR_NOERR 181
ISR_NOERR 182
ISR_NOERR 183
ISR_NOERR 184
ISR_NOERR 185
ISR_NOERR 186
ISR_NOERR 187
ISR_NOERR 188
ISR_NOERR 189
ISR_NOERR 190
ISR_NOERR 191
ISR_NOERR 192
ISR_NOERR 193
ISR_NOERR 194
ISR_NOERR 195
ISR_NOERR 196
ISR_NOERR 197
ISR_NOERR 198
ISR_NOERR 199
ISR_NOERR 200
ISR_NOERR 201
ISR_NOERR 202
ISR_NOERR 203
ISR_NOERR 204
ISR_NOERR 205
ISR_NOERR 206
ISR_NOERR 207
ISR_NOERR 208
ISR_NOERR 209
ISR_NOERR 210
ISR_NOERR 211
ISR_NOERR 212
ISR_NOERR 213
ISR_NOERR 214
ISR_NOERR 215
ISR_NOERR 216
ISR_NOERR 217
ISR_NOERR 218
ISR_NOERR 219
ISR_NOERR 220
ISR_NOERR 221
ISR_NOERR 222
ISR_NOERR 223
ISR_NOERR 224
ISR_NOERR 225
ISR_NOERR 226
ISR_NOERR 227
ISR_NOERR 228
ISR_NOERR 229
ISR_NOERR 230
ISR_NOERR 231
ISR_NOERR 232
ISR_NOERR 233
ISR_NOERR 234
ISR_NOERR 235
ISR_NOERR 236
ISR_NOERR 237
ISR_NOERR 238
ISR_NOERR 239
ISR_NOERR 240
ISR_NOERR 241
ISR_NOERR 242
ISR_NOERR 243
ISR_NOERR 244
ISR_NOERR 245
ISR_NOERR 246
ISR_NOERR 247
ISR_NOERR 248
ISR_NOERR 249
ISR_NOERR 250
ISR_NOERR 251
ISR_NOERR 252
ISR_NOERR 253
ISR_NOERR 254
ISR_NOERR 255

/* Stack on entry (top to bottom):
 *   vector, error_code, rip, cs, rflags[, rsp, ss]
 * Save all general-purpose registers, call the Nim dispatcher with a pointer
 * to the saved-register frame, align the stack for the System V call, then
 * restore and return through iretq. r12 holds the frame pointer across the
 * call (it is itself saved in the frame and restored by the pops below). */
katana_isr_common:
    /* Capture a TSC timestamp before saving the interrupted GPRs. */
    pushq %rax
    pushq %rdx
    rdtsc
    shlq $32, %rdx
    orq %rdx, %rax
    movq %rax, katana_isr_entry_tsc(%rip)
    popq %rdx
    popq %rax
    pushq %rax
    pushq %rbx
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %rbp
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15

    movq %rsp, %r12
    andq $-16, %rsp
    movq %r12, %rdi
    call katanaExceptionDispatch

    /* The dispatcher returns the frame pointer to resume; it may belong to
     * another task after a scheduler switch at interrupt return. */
    movq %rax, %rsp
    jmp katana_trap_return
.size katana_isr_common, .-katana_isr_common

/* Shared return router for both ISR and SYSCALL entries. rsp points at the
 * normalized ExceptionFrame; its errorCode field tags SYSCALL frames. */
.global katana_trap_return
.type katana_trap_return, @function
katana_trap_return:
    movabsq $FastSyscallMarker, %rax
    cmpq %rax, 128(%rsp)
    je .Lfast_syscall_return
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rbp
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbx
    popq %rax
    addq $16, %rsp          /* drop normalized vector and error code */
    iretq

.Lfast_syscall_return:
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rbp
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rbx
    popq %rax
    /* rsp = frame + 120; tail rsp is at 40(%rsp), rip at 16, rflags at 32.
     * RCX and R11 are clobbered by the SYSCALL ABI, so use them as the
     * scratch registers to restore RSP and load the SYSRET operands. */
    movq 40(%rsp), %rcx
    xchgq %rcx, %rsp
    movq 32(%rcx), %r11
    movq 16(%rcx), %rcx
    incq katana_sysret_count(%rip)
    sysretq
.size katana_trap_return, .-katana_trap_return

/* --- Stub address table and dedicated Double Fault IST stack ------------ */

.section .rodata
.balign 8
.global katana_isr_stub_table
katana_isr_stub_table:
    .quad katana_isr_0
    .quad katana_isr_1
    .quad katana_isr_2
    .quad katana_isr_3
    .quad katana_isr_4
    .quad katana_isr_5
    .quad katana_isr_6
    .quad katana_isr_7
    .quad katana_isr_8
    .quad katana_isr_9
    .quad katana_isr_10
    .quad katana_isr_11
    .quad katana_isr_12
    .quad katana_isr_13
    .quad katana_isr_14
    .quad katana_isr_15
    .quad katana_isr_16
    .quad katana_isr_17
    .quad katana_isr_18
    .quad katana_isr_19
    .quad katana_isr_20
    .quad katana_isr_21
    .quad katana_isr_22
    .quad katana_isr_23
    .quad katana_isr_24
    .quad katana_isr_25
    .quad katana_isr_26
    .quad katana_isr_27
    .quad katana_isr_28
    .quad katana_isr_29
    .quad katana_isr_30
    .quad katana_isr_31
    .quad katana_isr_32
    .quad katana_isr_33
    .quad katana_isr_34
    .quad katana_isr_35
    .quad katana_isr_36
    .quad katana_isr_37
    .quad katana_isr_38
    .quad katana_isr_39
    .quad katana_isr_40
    .quad katana_isr_41
    .quad katana_isr_42
    .quad katana_isr_43
    .quad katana_isr_44
    .quad katana_isr_45
    .quad katana_isr_46
    .quad katana_isr_47
    .quad katana_isr_48
    .quad katana_isr_49
    .quad katana_isr_50
    .quad katana_isr_51
    .quad katana_isr_52
    .quad katana_isr_53
    .quad katana_isr_54
    .quad katana_isr_55
    .quad katana_isr_56
    .quad katana_isr_57
    .quad katana_isr_58
    .quad katana_isr_59
    .quad katana_isr_60
    .quad katana_isr_61
    .quad katana_isr_62
    .quad katana_isr_63
    .quad katana_isr_64
    .quad katana_isr_65
    .quad katana_isr_66
    .quad katana_isr_67
    .quad katana_isr_68
    .quad katana_isr_69
    .quad katana_isr_70
    .quad katana_isr_71
    .quad katana_isr_72
    .quad katana_isr_73
    .quad katana_isr_74
    .quad katana_isr_75
    .quad katana_isr_76
    .quad katana_isr_77
    .quad katana_isr_78
    .quad katana_isr_79
    .quad katana_isr_80
    .quad katana_isr_81
    .quad katana_isr_82
    .quad katana_isr_83
    .quad katana_isr_84
    .quad katana_isr_85
    .quad katana_isr_86
    .quad katana_isr_87
    .quad katana_isr_88
    .quad katana_isr_89
    .quad katana_isr_90
    .quad katana_isr_91
    .quad katana_isr_92
    .quad katana_isr_93
    .quad katana_isr_94
    .quad katana_isr_95
    .quad katana_isr_96
    .quad katana_isr_97
    .quad katana_isr_98
    .quad katana_isr_99
    .quad katana_isr_100
    .quad katana_isr_101
    .quad katana_isr_102
    .quad katana_isr_103
    .quad katana_isr_104
    .quad katana_isr_105
    .quad katana_isr_106
    .quad katana_isr_107
    .quad katana_isr_108
    .quad katana_isr_109
    .quad katana_isr_110
    .quad katana_isr_111
    .quad katana_isr_112
    .quad katana_isr_113
    .quad katana_isr_114
    .quad katana_isr_115
    .quad katana_isr_116
    .quad katana_isr_117
    .quad katana_isr_118
    .quad katana_isr_119
    .quad katana_isr_120
    .quad katana_isr_121
    .quad katana_isr_122
    .quad katana_isr_123
    .quad katana_isr_124
    .quad katana_isr_125
    .quad katana_isr_126
    .quad katana_isr_127
    .quad katana_isr_128
    .quad katana_isr_129
    .quad katana_isr_130
    .quad katana_isr_131
    .quad katana_isr_132
    .quad katana_isr_133
    .quad katana_isr_134
    .quad katana_isr_135
    .quad katana_isr_136
    .quad katana_isr_137
    .quad katana_isr_138
    .quad katana_isr_139
    .quad katana_isr_140
    .quad katana_isr_141
    .quad katana_isr_142
    .quad katana_isr_143
    .quad katana_isr_144
    .quad katana_isr_145
    .quad katana_isr_146
    .quad katana_isr_147
    .quad katana_isr_148
    .quad katana_isr_149
    .quad katana_isr_150
    .quad katana_isr_151
    .quad katana_isr_152
    .quad katana_isr_153
    .quad katana_isr_154
    .quad katana_isr_155
    .quad katana_isr_156
    .quad katana_isr_157
    .quad katana_isr_158
    .quad katana_isr_159
    .quad katana_isr_160
    .quad katana_isr_161
    .quad katana_isr_162
    .quad katana_isr_163
    .quad katana_isr_164
    .quad katana_isr_165
    .quad katana_isr_166
    .quad katana_isr_167
    .quad katana_isr_168
    .quad katana_isr_169
    .quad katana_isr_170
    .quad katana_isr_171
    .quad katana_isr_172
    .quad katana_isr_173
    .quad katana_isr_174
    .quad katana_isr_175
    .quad katana_isr_176
    .quad katana_isr_177
    .quad katana_isr_178
    .quad katana_isr_179
    .quad katana_isr_180
    .quad katana_isr_181
    .quad katana_isr_182
    .quad katana_isr_183
    .quad katana_isr_184
    .quad katana_isr_185
    .quad katana_isr_186
    .quad katana_isr_187
    .quad katana_isr_188
    .quad katana_isr_189
    .quad katana_isr_190
    .quad katana_isr_191
    .quad katana_isr_192
    .quad katana_isr_193
    .quad katana_isr_194
    .quad katana_isr_195
    .quad katana_isr_196
    .quad katana_isr_197
    .quad katana_isr_198
    .quad katana_isr_199
    .quad katana_isr_200
    .quad katana_isr_201
    .quad katana_isr_202
    .quad katana_isr_203
    .quad katana_isr_204
    .quad katana_isr_205
    .quad katana_isr_206
    .quad katana_isr_207
    .quad katana_isr_208
    .quad katana_isr_209
    .quad katana_isr_210
    .quad katana_isr_211
    .quad katana_isr_212
    .quad katana_isr_213
    .quad katana_isr_214
    .quad katana_isr_215
    .quad katana_isr_216
    .quad katana_isr_217
    .quad katana_isr_218
    .quad katana_isr_219
    .quad katana_isr_220
    .quad katana_isr_221
    .quad katana_isr_222
    .quad katana_isr_223
    .quad katana_isr_224
    .quad katana_isr_225
    .quad katana_isr_226
    .quad katana_isr_227
    .quad katana_isr_228
    .quad katana_isr_229
    .quad katana_isr_230
    .quad katana_isr_231
    .quad katana_isr_232
    .quad katana_isr_233
    .quad katana_isr_234
    .quad katana_isr_235
    .quad katana_isr_236
    .quad katana_isr_237
    .quad katana_isr_238
    .quad katana_isr_239
    .quad katana_isr_240
    .quad katana_isr_241
    .quad katana_isr_242
    .quad katana_isr_243
    .quad katana_isr_244
    .quad katana_isr_245
    .quad katana_isr_246
    .quad katana_isr_247
    .quad katana_isr_248
    .quad katana_isr_249
    .quad katana_isr_250
    .quad katana_isr_251
    .quad katana_isr_252
    .quad katana_isr_253
    .quad katana_isr_254
    .quad katana_isr_255

.section .bss
.balign 8
.global katana_isr_entry_tsc
katana_isr_entry_tsc:
    .quad 0
.balign 16
.global katana_df_stack
katana_df_stack:
    .skip 16384
.global katana_df_stack_top
katana_df_stack_top:
