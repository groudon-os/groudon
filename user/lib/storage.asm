// user/lib/storage.asm — Shared Dual-Arch Scoped GFS CoW Client Helpers (0 bytes emitted on import)
// Dual-Arch (`sysv_x64` + `aapcs64`), 100% PIC, `--no-simd`, `contract`-proven.
//
// Namespace-local plain-English API (`import "user/lib/storage.asm" as storage`):
//   storage.ensure_port(port_slot_ptr) -> port_h
//   storage.strip_slashes(ptr, len) -> (new_ptr, new_len)
//   storage.split_parent_leaf(ptr, len) -> (parent_len, leaf_off)
//   storage.resolve_parent_dir(root_dir_h, path_ptr, path_len, open_rights, out_leaf_ptr, out_leaf_len) -> (parent_dir_h, owned_dir)
//   storage.tx_commit_wait(port_slot_ptr, dir_h, tx_id) -> err.OK or negative err

import "l0/ipc_types.asm" as ipc
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys

if_arch x86
    bits 64
end

HANDLE_SELF_JOB = (1 << 16) | 2

// ---- Machine-Checked Contracts ----

// hydro: function ensure_port(port_slot_ptr: *u64): u64
contract ensure_port
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 64
    stack_net 0
end

// hydro: function strip_slashes(ptr: *const u8, len: u64): (u64, u64)
contract strip_slashes
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function split_parent_leaf(ptr: *const u8, len: u64): (u64, u64)
contract split_parent_leaf
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// hydro: function resolve_parent_dir(root_dir_h: u64, path_ptr: *const u8, path_len: u64, open_rights: u64, out_leaf_ptr: *u64, out_leaf_len: *u64): (u64, u64)
contract resolve_parent_dir
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 128
    stack_net 0
end

// hydro: function tx_commit_wait(port_slot_ptr: *u64, dir_h: u64, tx_id: u64): i64
contract tx_commit_wait
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, abi.syscall_clobbers, flags
    stack_max 224
    stack_net 0
end

region text, align=16

    // ensure_port(port_slot_ptr) -> ret0 = port_h (or 0 on failure)
    // Lazily creates a 4-slot completion Port on HANDLE_SELF_JOB and caches it in *port_slot_ptr.
    align 4
    ensure_port:
        do
            let slot_p @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                r0 = 0
                ret
            end
            t0 = mem64[a0]
            if t0 ~= 0 then
                r0 := t0
                ret
            end
            frame save abi.lr, abi.s0, align 16
                slot_p := a0
                a0 = sc.SYS_PORT_CREATE
                movi @a1, HANDLE_SELF_JOB
                a2 = 4
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                else
                    mem64[slot_p] = r0
                end
            end
            ret
        end

    // strip_slashes(ptr, len) -> (ret0=new_ptr, ret1=new_len)
    // Trims leading and trailing '/' characters from a bounded byte span.
    align 4
    strip_slashes:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            r0 := a0
            r1 := a1
            while r1 >u 0 do
                t0 = mem8[r0]
                if t0 ~= '/' then
                    break
                end
                r0 += 1
                r1 -= 1
            end
            while r1 >u 0 do
                t0 := r1
                t0 -= 1
                t1 = mem8[r0 + t0]
                if t1 ~= '/' then
                    break
                end
                r1 -= 1
            end
            ret
        end

    // split_parent_leaf(ptr, len) -> (ret0=parent_len, ret1=leaf_off); (0, 0) if no '/'
    align 4
    split_parent_leaf:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            t0 := a1
            while t0 >u 0 do
                t0 -= 1
                t1 = mem8[a0 + t0]
                if t1 == '/' then
                    r0 := t0
                    r1 := t0
                    r1 += 1
                    ret
                end
            end
            r0 = 0
            r1 = 0
            ret
        end

    // resolve_parent_dir(root_dir_h, path_ptr, path_len, open_rights, out_leaf_ptr, out_leaf_len)
    //   -> (ret0=parent_dir_h, ret1=owned_dir) or (0, 0) on failure.
    // Iteratively walks nested subdirectories (e.g. "a/b/c.lua"), closing intermediate handles cleanly
    // and never closing root_dir_h. Sets owned_dir=1 when caller must close parent_dir_h.
    align 4
    resolve_parent_dir:
        do
            let root_h @ abi.s0, pp @ abi.s1, pl @ abi.s2, rights @ abi.s3, cur_dir @ abi.s4, pos @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            t0 = 0
            if a4 ~= 0 then
                mem64[a4] = t0
            end
            if a5 ~= 0 then
                mem64[a5] = t0
            end
            if a0 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            if a1 == 0 then
                r0 = 0
                r1 = 0
                ret
            end
            if a2 == 0 then
                r0 = 0
                r1 = 0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(out_p: u64, out_l: u64, scan: u64), align 16
                root_h := a0
                rights := a3
                mem64[stack + frame.out_p] = a4
                mem64[stack + frame.out_l] = a5

                a0 := a1
                a1 := a2
                invoke strip_slashes
                pp := r0
                pl := r1
                if pl == 0 then
                    r0 = 0
                    r1 = 0
                    goto .done
                end

                cur_dir := root_h
                pos = 0

            .walk_comp:
                if pos >=u pl then
                    goto .fail_close
                end

                // Find next '/' from pos..pl
                t1 := pos
                while t1 <u pl do
                    t0 = mem8[pp + t1]
                    if t0 == '/' then
                        break
                    end
                    t1 += 1
                end

                // No more '/' -> remaining slice [pos..pl) is the leaf name
                if t1 >=u pl then
                    t0 = mem64[stack + frame.out_p]
                    if t0 ~= 0 then
                        a0 := pp
                        a0 += pos
                        mem64[t0] = a0
                    end
                    t0 = mem64[stack + frame.out_l]
                    if t0 ~= 0 then
                        a0 := pl
                        a0 -= pos
                        mem64[t0] = a0
                    end
                    r0 := cur_dir
                    if cur_dir ~= root_h then
                        r1 = 1
                    else
                        r1 = 0
                    end
                    goto .done
                end

                // Component [pos..t1) is a subdirectory; open from cur_dir
                mem64[stack + frame.scan] = t1
                a0 = sc.SYS_DIR_OPEN
                a1 := cur_dir
                a2 := pp
                a2 += pos
                a3 := t1
                a3 -= pos
                a4 := rights
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    goto .fail_close
                end

                // Close previous intermediate dir handle (never close root_h)
                t0 := r0
                if cur_dir ~= root_h then
                    pos := t0
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cur_dir
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                    cur_dir := pos
                else
                    cur_dir := t0
                end

                // Advance past '/' and skip any redundant consecutive '/'
                pos = mem64[stack + frame.scan]
                pos += 1
                while pos <u pl do
                    t0 = mem8[pp + pos]
                    if t0 ~= '/' then
                        break
                    end
                    pos += 1
                end
                goto .walk_comp

            .fail_close:
                if cur_dir ~= root_h then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := cur_dir
                    a2 = 0
                    a3 = 0
                    a4 = 0
                    a5 = 0
                    invoke usys.u_syscall5
                end
                r0 = 0
                r1 = 0
            .done:
            end
            ret
        end

    // tx_commit_wait(port_slot_ptr, dir_h, tx_id) -> ret0 = err.OK or negative error code
    // Commits a GFS CoW transaction on *port_slot_ptr (lazily created) and waits for completion.
    // Aborts the transaction if port creation or SYS_FS_TX_COMMIT itself fails.
    align 4
    tx_commit_wait:
        do
            let dir_h @ abi.s0, tx_id @ abi.s1, fport @ abi.s2, err_code @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ev: u8[ipc.PortEvent.SIZE]), align 16
                dir_h := a1
                tx_id := a2
                invoke ensure_port
                if r0 == 0 then
                    err_code = err.ERR_OOM
                    goto .abort
                end
                fport := r0

                a0 = sc.SYS_FS_TX_COMMIT
                a1 := dir_h
                a2 := tx_id
                a3 := fport
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    err_code := r1
                    goto .abort
                end

                a0 = sc.SYS_PORT_WAIT
                a1 := fport
                addr_stack @a2, frame.ev
                a3 = 1
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr_stack @t0, frame.ev
                r0 = smem32[t0 + ipc.PortEvent.status]
                goto .done

            .abort:
                a0 = sc.SYS_FS_TX_ABORT
                a1 := dir_h
                a2 := tx_id
                a3 = 0
                a4 = 0
                a5 = 0
                invoke usys.u_syscall5
                r0 := err_code
            .done:
            end
            ret
        end
end
