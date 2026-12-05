// user/kahlua/host_test.asm — Native Linux x86-64 ELF64 Verification Suite for Kahlua Lua 5.5 VM
// Build: /home/skylearj/projects/kyogre/kyogre build --target sysv_x64 -o /tmp/opencode/kahlua_test user/kahlua/host_test.asm
// Run:   /tmp/opencode/kahlua_test

bits 64
org 0x400000

import "std/abi/elf64.asm" as elf
import "std/os/linux.asm" as linux
import "user/kahlua/kahlua_lib.asm" as kahlua

HEAP_BYTES = 131072   // Exact 128 KiB heap (proves GC stress test inside 128 KiB!)
OUT_CAP    = 1024

ehdr:
    emit elf.elf64_wx_header(entry=_start, base=ehdr, rx_size=text_end - ehdr, rw_off=text_end - ehdr, rw_vaddr=text_end, rw_filesz=0, rw_memsz=mem_end - text_end)

// ---- Helpers ----

// print_str(rdi=ptr, rsi=len)
print_str:
    push rdi
    push rsi
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, 1
    call linux.write_all
    pop rsi
    pop rdi
    ret

// run_test_ok(rdi=name, rsi=name_len, rdx=src, rcx=src_len, r8=exp, r9=exp_len)
// Initializes a fresh VM on test_heap (128 KiB), evaluates src with fuel=2000000,
// checks err == 0 AND output == exp!
run_test_ok:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    // Save args
    mov [rbp - 48], rdi   // name
    mov [rbp - 56], rsi   // name_len
    mov r12, rdx          // src
    mov r13, rcx          // src_len
    mov r14, r8           // exp
    mov r15, r9           // exp_len

    // Init fresh VM
    lea rdi, [rip + test_vm]
    lea rsi, [rip + test_heap]
    mov rdx, HEAP_BYTES
    call kahlua.kahlua_init
    test rax, rax
    jnz .fail

    // Eval
    lea rdi, [rip + test_vm]
    mov rsi, r12
    mov rdx, r13
    mov rcx, 2000000
    lea r8, [rip + test_out]
    mov r9, OUT_CAP
    call kahlua.kahlua_eval
    // rax = out_len, rdx = err
    test edx, edx
    jnz .fail_err
    cmp rax, r15
    jne .fail_out

    // Compare bytes
    xor rcx, rcx
    lea rbx, [rip + test_out]
.cmp_loop:
    cmp rcx, r15
    jae .pass
    mov al, [rbx + rcx]
    cmp al, [r14 + rcx]
    jne .fail_out
    inc rcx
    jmp .cmp_loop

.pass:
    lea rdi, [rip + s_pass]
    mov rsi, 7
    call print_str
    mov rdi, [rbp - 48]
    mov rsi, [rbp - 56]
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_pass]
    jmp .done

.fail_err:
    mov rbx, rax
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    mov rdi, [rbp - 48]
    mov rsi, [rbp - 56]
    call print_str
    lea rdi, [rip + s_got_err]
    mov rsi, 11
    call print_str
    lea rdi, [rip + test_out]
    mov rsi, rbx
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]
    jmp .done

.fail_out:
    mov rbx, rax
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    mov rdi, [rbp - 48]
    mov rsi, [rbp - 56]
    call print_str
    lea rdi, [rip + s_got_out]
    mov rsi, 7
    call print_str
    lea rdi, [rip + test_out]
    mov rsi, rbx
    call print_str
    lea rdi, [rip + s_exp_out]
    mov rsi, 7
    call print_str
    mov rdi, r14
    mov rsi, r15
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]
    jmp .done

.fail:
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    mov rdi, [rbp - 48]
    mov rsi, [rbp - 56]
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]

.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

// run_test_err(rdi=name, rsi=name_len, rdx=src, rcx=src_len, r8=expected_err_code, r9=fuel)
run_test_err:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov [rbp - 48], rdi
    mov [rbp - 56], rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8   // expected err code
    mov r15, r9   // fuel

    lea rdi, [rip + test_vm]
    lea rsi, [rip + test_heap]
    mov rdx, HEAP_BYTES
    call kahlua.kahlua_init
    test rax, rax
    jnz .e_fail

    lea rdi, [rip + test_vm]
    mov rsi, r12
    mov rdx, r13
    mov rcx, r15
    lea r8, [rip + test_out]
    mov r9, OUT_CAP
    call kahlua.kahlua_eval
    // rdx = err
    cmp edx, r14d
    jne .e_fail

    lea rdi, [rip + s_pass]
    mov rsi, 7
    call print_str
    mov rdi, [rbp - 48]
    mov rsi, [rbp - 56]
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_pass]
    jmp .e_done

.e_fail:
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    mov rdi, [rbp - 48]
    mov rsi, [rbp - 56]
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]

.e_done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

_start:
    lea rdi, [rip + s_banner]
    mov rsi, s_banner_end - s_banner
    call print_str

    // 1. Arithmetic (i64, f64, floor // & %, div-by-zero)
    lea rdi, [rip + tn_1]
    mov rsi, tn_1_e - tn_1
    lea rdx, [rip + tc_1]
    mov rcx, tc_1_e - tc_1
    lea r8,  [rip + te_1]
    mov r9,  te_1_e - te_1
    call run_test_ok

    // 2. Tables, table.create, pairs, ipairs, table.insert/remove/concat, string & math stdlib
    lea rdi, [rip + tn_2]
    mov rsi, tn_2_e - tn_2
    lea rdx, [rip + tc_2]
    mov rcx, tc_2_e - tc_2
    lea r8,  [rip + te_2]
    mov r9,  te_2_e - te_2
    call run_test_ok

    // 3. Closures & per-iteration for-loop upvalue capture
    lea rdi, [rip + tn_3]
    mov rsi, tn_3_e - tn_3
    lea rdx, [rip + tc_3]
    mov rcx, tc_3_e - tc_3
    lea r8,  [rip + te_3]
    mov r9,  te_3_e - te_3
    call run_test_ok

    // 4a. Lua 5.5 global declarations (runtime behavior, contextual global, lexical scoping, global none, reinit error)
    lea rdi, [rip + tn_4a]
    mov rsi, tn_4a_e - tn_4a
    lea rdx, [rip + tc_4a]
    mov rcx, tc_4a_e - tc_4a
    lea r8,  [rip + te_4a]
    mov r9,  te_4a_e - te_4a
    call run_test_ok

    // 4b. Lua 5.5 global <const> X write -> compile error
    lea rdi, [rip + tn_4b]
    mov rsi, tn_4b_e - tn_4b
    lea rdx, [rip + tc_4b]
    mov rcx, tc_4b_e - tc_4b
    mov r8,  kahlua.KAHLUA_ERR_COMP
    mov r9,  100000
    call run_test_err

    // 4c. Lua 5.5 global <const> * undeclared write -> compile error
    lea rdi, [rip + tn_4c]
    mov rsi, tn_4c_e - tn_4c
    lea rdx, [rip + tc_4c]
    mov rcx, tc_4c_e - tc_4c
    mov r8,  kahlua.KAHLUA_ERR_COMP
    mov r9,  100000
    call run_test_err

    // 5a. Lua 5.5 numeric for-loop var direct assign -> compile error
    lea rdi, [rip + tn_5a]
    mov rsi, tn_5a_e - tn_5a
    lea rdx, [rip + tc_5a]
    mov rcx, tc_5a_e - tc_5a
    mov r8,  kahlua.KAHLUA_ERR_COMP
    mov r9,  100000
    call run_test_err

    // 5b. Lua 5.5 numeric for-loop var closure assign -> compile error
    lea rdi, [rip + tn_5b]
    mov rsi, tn_5b_e - tn_5b
    lea rdx, [rip + tc_5b]
    mov rcx, tc_5b_e - tc_5b
    mov r8,  kahlua.KAHLUA_ERR_COMP
    mov r9,  100000
    call run_test_err

    // 5c. Lua 5.5 generic for-loop 1st var assign -> compile error
    lea rdi, [rip + tn_5c]
    mov rsi, tn_5c_e - tn_5c
    lea rdx, [rip + tc_5c]
    mov rcx, tc_5c_e - tc_5c
    mov r8,  kahlua.KAHLUA_ERR_COMP
    mov r9,  100000
    call run_test_err

    // 5d. Lua 5.5 generic for-loop 2nd var mutable -> OK
    lea rdi, [rip + tn_5d]
    mov rsi, tn_5d_e - tn_5d
    lea rdx, [rip + tc_5d]
    mov rcx, tc_5d_e - tc_5d
    lea r8,  [rip + te_5d]
    mov r9,  te_5d_e - te_5d
    call run_test_ok

    // 6a. Lua 5.5 named varargs (args.n, args[1], mutation reflected in ...)
    lea rdi, [rip + tn_6a]
    mov rsi, tn_6a_e - tn_6a
    lea rdx, [rip + tc_6a]
    mov rcx, tc_6a_e - tc_6a
    lea r8,  [rip + te_6a]
    mov r9,  te_6a_e - te_6a
    call run_test_ok

    // 6b. Lua 5.5 named vararg binding is <const> -> compile error
    lea rdi, [rip + tn_6b]
    mov rsi, tn_6b_e - tn_6b
    lea rdx, [rip + tc_6b]
    mov rcx, tc_6b_e - tc_6b
    mov r8,  kahlua.KAHLUA_ERR_COMP
    mov r9,  100000
    call run_test_err

    // 7. External zero-copy string (equality + table key lookup both ways!)
    lea rdi, [rip + test_vm]
    lea rsi, [rip + test_heap]
    mov rdx, HEAP_BYTES
    call kahlua.kahlua_init
    lea rdi, [rip + test_vm]
    lea rsi, [rip + ext_ro_val]
    mov rdx, ext_ro_val_e - ext_ro_val
    call kahlua.kahlua_new_ext_str
    mov rcx, rax
    lea rdi, [rip + test_vm]
    lea rsi, [rip + ext_name]
    mov rdx, 3
    call kahlua.kahlua_set_global_str
    lea rdi, [rip + test_vm]
    lea rsi, [rip + tc_7]
    mov rdx, tc_7_e - tc_7
    mov rcx, 200000
    lea r8,  [rip + test_out]
    mov r9,  OUT_CAP
    call kahlua.kahlua_eval
    test edx, edx
    jnz .t7_fail
    cmp rax, te_7_e - te_7
    jne .t7_fail
    xor rcx, rcx
    lea rbx, [rip + test_out]
    lea r14, [rip + te_7]
.t7_cmp:
    cmp rcx, te_7_e - te_7
    jae .t7_pass
    mov al, [rbx + rcx]
    cmp al, [r14 + rcx]
    jne .t7_fail
    inc rcx
    jmp .t7_cmp
.t7_pass:
    lea rdi, [rip + s_pass]
    mov rsi, 7
    call print_str
    lea rdi, [rip + tn_7]
    mov rsi, tn_7_e - tn_7
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_pass]
    jmp .t7_done
.t7_fail:
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    lea rdi, [rip + tn_7]
    mov rsi, tn_7_e - tn_7
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]
.t7_done:

    // 8a. pcall / error unwinding
    lea rdi, [rip + tn_8a]
    mov rsi, tn_8a_e - tn_8a
    lea rdx, [rip + tc_8a]
    mov rcx, tc_8a_e - tc_8a
    lea r8,  [rip + te_8a]
    mov r9,  te_8a_e - te_8a
    call run_test_ok

    // 8b. Instruction fuel cutoff on `while true do end`
    lea rdi, [rip + tn_8b]
    mov rsi, tn_8b_e - tn_8b
    lea rdx, [rip + tc_8b]
    mov rcx, tc_8b_e - tc_8b
    mov r8,  kahlua.KAHLUA_ERR_FUEL
    mov r9,  5000
    call run_test_err

    // 8c. Instruction fuel cutoff even across `pcall(function() while true do end end)`
    lea rdi, [rip + tn_8c]
    mov rsi, tn_8c_e - tn_8c
    lea rdx, [rip + tc_8c]
    mov rcx, tc_8c_e - tc_8c
    mov r8,  kahlua.KAHLUA_ERR_FUEL
    mov r9,  5000
    call run_test_err

    // 9. Mark-sweep GC stress loop inside 128 KiB heap (3000 tables + 3000 strings)
    lea rdi, [rip + tn_9]
    mov rsi, tn_9_e - tn_9
    lea rdx, [rip + tc_9]
    mov rcx, tc_9_e - tc_9
    lea r8,  [rip + te_9]
    mov r9,  te_9_e - te_9
    call run_test_ok

    // 10. Core language (repeat..until, break, multi-assign swap, multi-return, comments, tonumber/tostring/assert)
    lea rdi, [rip + tn_10]
    mov rsi, tn_10_e - tn_10
    lea rdx, [rip + tc_10]
    mov rcx, tc_10_e - tc_10
    lea r8,  [rip + te_10]
    mov r9,  te_10_e - te_10
    call run_test_ok

    // 11. Host native registration & dispatch (kahlua_register_native + kahlua_set_host_dispatch)
    lea rdi, [rip + test_vm]
    lea rsi, [rip + test_heap]
    mov rdx, HEAP_BYTES
    call kahlua.kahlua_init
    lea rdi, [rip + test_vm]
    lea rsi, [rip + host_fn_dispatch]
    call kahlua.kahlua_set_host_dispatch
    lea rdi, [rip + test_vm]
    lea rsi, [rip + host_fn_name]
    mov rdx, 8
    mov rcx, 101
    call kahlua.kahlua_register_native
    lea rdi, [rip + test_vm]
    lea rsi, [rip + tc_11]
    mov rdx, tc_11_e - tc_11
    mov rcx, 200000
    lea r8,  [rip + test_out]
    mov r9,  OUT_CAP
    call kahlua.kahlua_eval
    test edx, edx
    jnz .t11_fail
    cmp rax, te_11_e - te_11
    jne .t11_fail
    xor rcx, rcx
    lea rbx, [rip + test_out]
    lea r14, [rip + te_11]
.t11_cmp:
    cmp rcx, te_11_e - te_11
    jae .t11_pass
    mov al, [rbx + rcx]
    cmp al, [r14 + rcx]
    jne .t11_fail
    inc rcx
    jmp .t11_cmp
.t11_pass:
    lea rdi, [rip + s_pass]
    mov rsi, 7
    call print_str
    lea rdi, [rip + tn_11]
    mov rsi, tn_11_e - tn_11
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_pass]
    jmp .t11_done
.t11_fail:
    lea rdi, [rip + s_fail]
    mov rsi, 7
    call print_str
    lea rdi, [rip + tn_11]
    mov rsi, tn_11_e - tn_11
    call print_str
    lea rdi, [rip + s_nl]
    mov rsi, 1
    call print_str
    inc qword [rip + n_fail]
.t11_done:

    // Summary & exit
    mov rax, [rip + n_fail]
    test rax, rax
    jnz .exit_fail
    lea rdi, [rip + s_all_ok]
    mov rsi, s_all_ok_e - s_all_ok
    call print_str
    xor rdi, rdi
    call linux.exit
.exit_fail:
    lea rdi, [rip + s_some_fail]
    mov rsi, s_some_fail_e - s_some_fail
    call print_str
    mov rdi, 1
    call linux.exit

// Host native callback for Test 11: host_add(vm=rdi, native_id=rsi, nargs=rdx) -> 1 (writes int 1337 to vm.stack[base])
// Note: vm.stack is at offset 56, and nargs=0 means result slot is vm.stack[vm.stack_top] (or base = vm.stack_top - nargs)
host_fn_dispatch:
    // rdi = vm, rsi = native_id (101), rdx = nargs
    cmp esi, 101
    jne .hfd_err
    mov rax, [rdi + 56]        // vm.stack
    mov ecx, [rdi + 136]       // vm.stack_top
    sub ecx, edx               // base = stack_top - nargs
    shl rcx, 4                 // * 16
    mov dword [rax + rcx], 2   // KVAL_INT
    mov dword [rax + rcx + 4], 0
    mov qword [rax + rcx + 8], 1337
    mov rax, 1
    ret
.hfd_err:
    mov rax, -1
    ret

// ---- Emitted Code & Rodata ----
emit linux.text
emit kahlua.text
emit kahlua.rodata

// ---- Test Strings ----
s_banner:    byte "=== Kahlua Lua 5.5 VM Native Linux Host Verification ===\n"
s_banner_end:
s_pass:      byte "[PASS] "
s_fail:      byte "[FAIL] "
s_got_err:   byte " | err:    "
s_got_out:   byte " | got="
s_exp_out:   byte " | exp="
s_nl:        byte "\n"
s_all_ok:    byte "=== ALL KAHLUA TESTS PASSED ===\n"
s_all_ok_e:
s_some_fail: byte "=== SOME KAHLUA TESTS FAILED ===\n"
s_some_fail_e:

ext_name:     byte "EXT"
ext_ro_val:   byte "hello_ext_zero_copy"
ext_ro_val_e:

// Test 1: Arithmetic
tn_1: byte "1. Arithmetic (i64, f64, floor // & %, div-by-zero)"
tn_1_e:
tc_1: byte "print(-7 // 3, -7 % 3, 7 // -3, 7 % -3, 1.5 + 2.25, 10 / 4)\nlocal ok1 = pcall(function() return 1 // 0 end)\nlocal ok2 = pcall(function() return 1 % 0 end)\nprint(ok1, ok2, math.floor(-2.3), math.ceil(-2.3), math.abs(-9), math.min(5, 2, 8), math.max(5, 2, 8))"
tc_1_e:
te_1: byte "-3\t2\t-3\t-2\t3.75\t2.5\nfalse\tfalse\t-3\t-2\t9\t2\t8\n"
te_1_e:

// Test 2: Tables & stdlib
tn_2: byte "2. Tables, table.create, pairs, ipairs, insert/remove/concat, string, methods"
tn_2_e:
tc_2: byte "local t = {a = 1, 10, 20}\nlocal e = table.create(32, 8)\ntable.insert(t, 30)\ntable.insert(t, 2, 15)\nlocal rem = table.remove(t, 2)\nlocal sum = 0\nfor i, v in ipairs(t) do sum = sum + i * v end\nlocal kcnt = 0\nfor k, v in pairs(t) do kcnt = kcnt + 1 end\nlocal obj = { x = 10 }\nfunction obj:add(d) self.x = self.x + d; return self.x end\nlocal s = string.upper(string.sub('hello world', 1, 5))\nlocal f1, f2 = string.find('abcdef', 'cd')\nprint(#t, #e, t.a, rem, sum, kcnt, table.concat(t, '-'), obj:add(5), s, string.lower('XY'), f1, f2, type(e))"
tc_2_e:
te_2: byte "3\t0\t1\t15\t140\t4\t10-20-30\t15\tHELLO\txy\t3\t4\ttable\n"
te_2_e:

// Test 3: Closures & per-iteration for-loop upvalue capture
tn_3: byte "3. Closures & per-iteration for-loop upvalue capture"
tn_3_e:
tc_3: byte "local function make_ctr(n) return function() n = n + 1; return n end end\nlocal c = make_ctr(10)\nlocal fns = {}\nfor i = 1, 5 do fns[i] = function() return i end end\nprint(c(), c(), fns[1](), fns[3](), fns[5]())"
tc_3_e:
te_3: byte "11\t12\t1\t3\t5\n"
te_3_e:

// Test 4a: Lua 5.5 global declarations
tn_4a: byte "4a. Lua 5.5 global declarations (init, reinit err, contextual, block scope, none)"
tn_4a_e:
tc_4a: byte "global x = 1\nglobal flag = false\nlocal ok1 = pcall(function() global x = 2 end)\nlocal ok2 = pcall(function() global flag = true end)\nglobal none = 5\nglobal function gfn(a) return a * 2 end\nlocal v = 10\ndo global v; v = 99 end\nlocal global = 7\nlocal t = { global = 9 }\nprint(x, ok1, ok2, none, gfn(21), v, _ENV.v, global, t.global)"
tc_4a_e:
te_4a: byte "1\tfalse\tfalse\t5\t42\t10\t99\t7\t9\n"
te_4a_e:

// Test 4b: global <const> X write -> compile error
tn_4b: byte "4b. Lua 5.5 global <const> X write -> compile error"
tn_4b_e:
tc_4b: byte "global <const> X = 42\nX = 99"
tc_4b_e:

// Test 4c: global <const> * undeclared write -> compile error
tn_4c: byte "4c. Lua 5.5 global <const> * undeclared write -> compile error"
tn_4c_e:
tc_4c: byte "global <const> *\nundecl = 1"
tc_4c_e:

// Test 5a: numeric for var direct assign -> compile error
tn_5a: byte "5a. Lua 5.5 numeric for control var direct assign -> compile error"
tn_5a_e:
tc_5a: byte "for i = 1, 3 do i = 9 end"
tc_5a_e:

// Test 5b: numeric for var closure assign -> compile error
tn_5b: byte "5b. Lua 5.5 numeric for control var closure assign -> compile error"
tn_5b_e:
tc_5b: byte "for i = 1, 3 do local f = function() i = 9 end end"
tc_5b_e:

// Test 5c: generic for 1st var assign -> compile error
tn_5c: byte "5c. Lua 5.5 generic for 1st control var assign -> compile error"
tn_5c_e:
tc_5c: byte "for k, v in pairs({a=1}) do k = 'x' end"
tc_5c_e:

// Test 5d: generic for 2nd var mutable -> OK
tn_5d: byte "5d. Lua 5.5 generic for 2nd var mutable -> OK"
tn_5d_e:
tc_5d: byte "for k, v in pairs({a=1}) do v = 0; print(k, v) end"
tc_5d_e:
te_5d: byte "a\t0\n"
te_5d_e:

// Test 6a: Lua 5.5 named varargs
tn_6a: byte "6a. Lua 5.5 named varargs (args.n, args[1], mutation reflected in ...)"
tn_6a_e:
tc_6a: byte "local function f(a, ...args)\n  local n0, v1 = args.n, args[1]\n  args[1] = 99\n  args.n = 2\n  local x, y = ...\n  return a, n0, v1, select('#', ...), x, y\nend\nprint(f(10, 20, 30, 40))"
tc_6a_e:
te_6a: byte "10\t3\t20\t2\t99\t30\n"
te_6a_e:

// Test 6b: Lua 5.5 named vararg binding is <const> -> compile error
tn_6b: byte "6b. Lua 5.5 named vararg binding is <const> -> compile error"
tn_6b_e:
tc_6b: byte "local function f(...args) args = {} end"
tc_6b_e:

// Test 7: External zero-copy string
tn_7: byte "7. External zero-copy string (equality + table key lookup)"
tn_7_e:
tc_7: byte "local t = {}\nt['hello_ext_zero_copy'] = 777\nlocal t2 = {}\nt2[EXT] = 888\nprint(EXT == 'hello_ext_zero_copy', #EXT, t[EXT], t2['hello_ext_zero_copy'])"
tc_7_e:
te_7: byte "true\t19\t777\t888\n"
te_7_e:

// Test 8a: pcall / error unwinding
tn_8a: byte "8a. pcall / error unwinding"
tn_8a_e:
tc_8a: byte "local ok, err = pcall(function() error('boom') end)\nlocal ok2, v = pcall(function(a, b) return a + b end, 19, 23)\nprint(ok, err, ok2, v)"
tc_8a_e:
te_8a: byte "false\tboom\ttrue\t42\n"
te_8a_e:

// Test 8b: Fuel cutoff
tn_8b: byte "8b. Instruction fuel cutoff on infinite loop"
tn_8b_e:
tc_8b: byte "while true do end"
tc_8b_e:

// Test 8c: Fuel cutoff across pcall
tn_8c: byte "8c. Instruction fuel cutoff across pcall"
tn_8c_e:
tc_8c: byte "pcall(function() while true do end end)"
tc_8c_e:

// Test 9: Mark-sweep GC stress loop inside 128 KiB heap
tn_9: byte "9. Mark-sweep GC stress loop (3000 tables + strings in 128 KiB heap)"
tn_9_e:
tc_9: byte "local acc = 0\nfor i = 1, 3000 do\n  local t = { i, 's_' .. i, a = i * 2 }\n  acc = acc + t[1]\nend\nprint(acc)"
tc_9_e:
te_9: byte "4501500\n"
te_9_e:

// Test 10: Core language features
tn_10: byte "10. Core Lua (repeat..until, break, multi-assign/return, comments, tonumber/assert)"
tn_10_e:
tc_10: byte "-- line comment\n--[[ block\ncomment ]]\nlocal a, b = 1, 2\na, b = b, a\nlocal function pair() return 10, 20 end\nlocal x, y = pair()\nlocal n = 0\nrepeat\n  local step = 2\n  n = n + step\nuntil n >= 6\nlocal brk = 0\nfor i = 1, 10 do\n  if i == 4 then break end\n  brk = brk + i\nend\nlocal sc = (false and 1) or (nil or 'ok')\nprint(a, b, x, y, n, brk, sc, tonumber('ff', 16), tostring(true), assert(123))"
tc_10_e:
te_10: byte "2\t1\t10\t20\t6\t6\tok\t255\ttrue\t123\n"
te_10_e:

// Test 11: Host native registration & dispatch
host_fn_name: byte "host_val"
tn_11: byte "11. Host native registration & dispatch (kahlua_register_native)"
tn_11_e:
tc_11: byte "print(host_val())"
tc_11_e:
te_11: byte "1337\n"
te_11_e:

align 4096
text_end:

// ---- BSS (RW, nobits) ----
test_vm   = text_end
test_heap = test_vm + kahlua.KAHLUA_VM_SIZE
test_out  = test_heap + HEAP_BYTES
n_pass    = test_out + OUT_CAP
n_fail    = n_pass + 8
mem_end   = n_fail + 4096
