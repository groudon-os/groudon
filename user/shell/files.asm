// user/shell/files.asm — Dual-Arch GFS Client Adapter (Zero-Byte-On-Import, 100% PIC)
// Uses a dedicated private 4-slot Port (`fs_port_h`) for synchronous CoW commits so
// it NEVER nests or waits on shell's main event Port.

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/system_calls.asm" as usys
import "user/lib/helpers.asm" as uuser
import "user/lib/console_messages.asm" as pcon

if_arch x86
    bits 64
end

FS_MAX_FILE_BYTES = devt.GFS_FILE_VMO_MAX_PAGES * devt.GFS_BLOCK_SIZE // 256 KiB
FS_CHUNK_BYTES    = devt.GFS_BLOCK_SIZE                               // 4 KiB per WRITE_EXTENT op
FS_MAX_PATH_LEN   = 127
FS_MAX_COMP_LEN   = 27
FS_DIR_ENT_SIZE   = 32
FS_DIR_BUF_BYTES  = 2048            // 64 * 32 B entries (GFS_MAX_INODES == 63)

region rodata
    fs_str_dir_suf:  byte "/\n", 0
    fs_str_sz_pre:   byte " (", 0
    fs_str_sz_suf:   byte " B)\n", 0
end

region bss, write, nobits, align=16
    fs_root_h:       reserve u64
    fs_port_h:       reserve u64
    fs_ready:        reserve u64
    fs_dents:        reserve u8[FS_DIR_BUF_BYTES]
    fs_stat_buf:     reserve u8[devt.FileStat.SIZE]
    fs_txop_buf:     reserve u8[devt.FsTxOp.SIZE]
    fs_ev_buf:       reserve u8[ipc.PortEvent.SIZE]
    fs_dec_rev:      reserve u8[24]
end

region text, exec, align=16

    // fs_is_ready() -> ret0 = 1 if GFS mounted & private port ready, else 0
    align 4
    fs_is_ready:
        do
            let r0 @ abi.ret0, t0 @ abi.t0
            addr @t0, fs_ready
            r0 = mem64[t0]
            ret
        end

    // fs_init(arg0=root_dir_h) -> ret0 = err.OK (0) or negative err
    // Creates a dedicated private 4-slot Port (`fs_port_h`) for synchronous tx commits.
    align 4
    fs_init:
        do
            let dir_h @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                dir_h = a0
                t1 = 0
                addr @t0, fs_ready
                mem64[t0] = t1
                addr @t0, fs_root_h
                mem64[t0] = t1
                addr @t0, fs_port_h
                mem64[t0] = t1

                if dir_h == 0 then
                    r0 = err.ERR_BAD_HANDLE
                    goto .done
                end

                a0 = sc.SYS_PORT_CREATE
                movi @a1, pcon.H_SLOT_SELF_JOB
                a2 = 4
                a3 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, fs_root_h
                mem64[t0] = dir_h
                addr @t0, fs_port_h
                mem64[t0] = r0
                addr @t0, fs_ready
                t1 = 1
                mem64[t0] = t1
                r0 = err.OK
            .done:
            end
            ret
        end

    // fs_validate_path(arg0=ptr, arg1=len) -> ret0 = 1 (valid) or 0 (invalid)
    // Rejects: empty, len > 127, leading '/', trailing '/', '//', '.' or '..' components,
    //          NUL bytes, or any component > 27 bytes.
    align 4
    fs_validate_path:
        do
            let ptr @ abi.arg0, plen @ abi.arg1
            let i @ abi.arg2, cstart @ abi.arg3, clen @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if ptr == 0 then
                r0 = 0
                ret
            end
            if plen == 0 then
                r0 = 0
                ret
            end
            if plen >u FS_MAX_PATH_LEN then
                r0 = 0
                ret
            end
            // Reject leading '/'
            t0 = mem8[ptr]
            if t0 == '/' then
                r0 = 0
                ret
            end
            // Reject trailing '/'
            t1 = plen
            t1 -= 1
            t0 = mem8[ptr + t1]
            if t0 == '/' then
                r0 = 0
                ret
            end

            i = 0
            cstart = 0
            clen = 0
            while i <u plen do
                t0 = mem8[ptr + i]
                if t0 == 0 then
                    r0 = 0
                    ret
                end
                if t0 == '/' then
                    // Reject '//' and >27 byte components
                    if clen == 0 then
                        r0 = 0
                        ret
                    end
                    if clen >u FS_MAX_COMP_LEN then
                        r0 = 0
                        ret
                    end
                    // Reject '.' and '..'
                    if clen == 1 then
                        t1 = mem8[ptr + cstart]
                        if t1 == '.' then
                            r0 = 0
                            ret
                        end
                    elseif clen == 2 then
                        t1 = mem8[ptr + cstart]
                        if t1 == '.' then
                            t1 = ptr
                            t1 += cstart
                            t1 = mem8[t1 + 1]
                            if t1 == '.' then
                                r0 = 0
                                ret
                            end
                        end
                    end
                    cstart = i
                    cstart += 1
                    clen = 0
                else
                    clen += 1
                    if clen >u FS_MAX_COMP_LEN then
                        r0 = 0
                        ret
                    end
                end
                i += 1
            end

            // Validate final component
            if clen == 0 then
                r0 = 0
                ret
            end
            if clen >u FS_MAX_COMP_LEN then
                r0 = 0
                ret
            end
            if clen == 1 then
                t1 = mem8[ptr + cstart]
                if t1 == '.' then
                    r0 = 0
                    ret
                end
            elseif clen == 2 then
                t1 = mem8[ptr + cstart]
                if t1 == '.' then
                    t1 = ptr
                    t1 += cstart
                    t1 = mem8[t1 + 1]
                    if t1 == '.' then
                        r0 = 0
                        ret
                    end
                end
            end
            r0 = 1
            ret
        end

    // Internal helper: fs_append_bytes(a0=dst, a1=wpos, a2=cap, a3=src, a4=slen) -> r0=new_wpos
    align 4
    fs_append_bytes:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, src @ abi.arg3, slen @ abi.arg4
            let r0 @ abi.ret0, i @ abi.arg5, t0 @ abi.t0
            r0 := wpos
            i = 0
            while i <u slen do
                if r0 >=u cap then
                    break
                end
                t0 = mem8[src + i]
                mem8[dst + r0] = t0
                r0 += 1
                i += 1
            end
            ret
        end

    // Internal helper: fs_append_cstr(a0=dst, a1=wpos, a2=cap, a3=cstr) -> r0=new_wpos
    align 4
    fs_append_cstr:
        do
            let dst @ abi.arg0, wpos @ abi.arg1, cap @ abi.arg2, src @ abi.arg3
            let r0 @ abi.ret0, i @ abi.arg4, t0 @ abi.t0
            r0 := wpos
            i = 0
            while r0 <u cap do
                t0 = mem8[src + i]
                if t0 == 0 then
                    break
                end
                mem8[dst + r0] = t0
                r0 += 1
                i += 1
            end
            ret
        end

    // Internal helper: fs_append_u64(a0=dst, a1=wpos, a2=cap, a3=val) -> r0=new_wpos
    align 4
    fs_append_u64:
        do
            let dst @ abi.s0, wpos @ abi.s1, cap @ abi.s2, val @ abi.s3, cnt @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                dst = a0
                wpos = a1
                cap = a2
                val = a3
                if val == 0 then
                    if wpos <u cap then
                        t0 = '0'
                        mem8[dst + wpos] = t0
                        wpos += 1
                    end
                    r0 := wpos
                    goto .done
                end
                cnt = 0
                while val ~= 0 do
                    a0 := val
                    a1 = 10
                    invoke uuser.g_umod_u64
                    r0 += '0'
                    addr @t0, fs_dec_rev
                    mem8[t0 + cnt] = r0
                    cnt += 1
                    a0 := val
                    a1 = 10
                    invoke uuser.g_udiv_u64
                    val = r0
                end
                while cnt ~= 0 do
                    cnt -= 1
                    if wpos >=u cap then
                        break
                    end
                    addr @t0, fs_dec_rev
                    t1 = mem8[t0 + cnt]
                    mem8[dst + wpos] = t1
                    wpos += 1
                end
                r0 := wpos
            .done:
            end
            ret
        end

    // fs_list(arg0=out_buf, arg1=out_cap) -> (ret0=bytes_written, ret1=err)
    // Calls SYS_DIR_LIST and formats entries one per line:
    //   `<name> (<size> B)\n` for files, `<name>/\n` for directories.
    align 4
    fs_list:
        do
            let obuf @ abi.s0, ocap @ abi.s1, cnt @ abi.s2, idx @ abi.s3, wpos @ abi.s4, ent @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(nlen: u64, fsz: u64, fh: u64), align 16
                obuf = a0
                ocap = a1
                wpos = 0

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = 0
                    r1 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 = sc.SYS_DIR_LIST
                addr @t0, fs_root_h
                a1 = mem64[t0]
                addr @a2, fs_dents
                movi @a3, FS_DIR_BUF_BYTES
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 = 0
                    goto .done
                end
                cnt = r0
                idx = 0
                while idx <u cnt do
                    ent = idx
                    ent <<= 5                       // * 32 (FS_DIR_ENT_SIZE)
                    addr @t0, fs_dents
                    ent += t0

                    t0 = mem8[ent + 6]              // name_len
                    if t0 >u 24 then
                        t0 = 24
                    end
                    mem64[stack + frame.nlen] = t0

                    // Append <name>
                    a0 := obuf
                    a1 := wpos
                    a2 := ocap
                    a3 := ent
                    a3 += 8
                    a4 := t0
                    invoke fs_append_bytes
                    wpos = r0

                    t0 = mem16[ent + 4]             // kind
                    if t0 == devt.GFS_INO_DIR then
                        a0 := obuf
                        a1 := wpos
                        a2 := ocap
                        addr @a3, fs_str_dir_suf
                        invoke fs_append_cstr
                        wpos = r0
                    else
                        // Stat file to fetch exact byte size
                        t1 = 0
                        mem64[stack + frame.fsz] = t1
                        a0 = sc.SYS_FILE_OPEN
                        addr @t0, fs_root_h
                        a1 = mem64[t0]
                        a2 := ent
                        a2 += 8
                        a3 = mem64[stack + frame.nlen]
                        a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                        invoke usys.u_syscall5
                        if r1 == err.OK then
                            mem64[stack + frame.fh] = r0
                            a0 = sc.SYS_FILE_STAT
                            a1 = mem64[stack + frame.fh]
                            addr @a2, fs_stat_buf
                            invoke usys.u_syscall5
                            if r1 == err.OK then
                                addr @t0, fs_stat_buf
                                t1 = mem64[t0 + devt.FileStat.size_bytes]
                                mem64[stack + frame.fsz] = t1
                            end
                            a0 = sc.SYS_HANDLE_CLOSE
                            a1 = mem64[stack + frame.fh]
                            invoke usys.u_syscall5
                        end

                        a0 := obuf
                        a1 := wpos
                        a2 := ocap
                        addr @a3, fs_str_sz_pre
                        invoke fs_append_cstr
                        wpos = r0

                        a0 := obuf
                        a1 := wpos
                        a2 := ocap
                        a3 = mem64[stack + frame.fsz]
                        invoke fs_append_u64
                        wpos = r0

                        a0 := obuf
                        a1 := wpos
                        a2 := ocap
                        addr @a3, fs_str_sz_suf
                        invoke fs_append_cstr
                        wpos = r0
                    end

                    idx += 1
                end
                r0 := wpos
                r1 = err.OK
            .done:
            end
            ret
        end

    // fs_read(arg0=path, arg1=plen, arg2=out_buf, arg3=out_cap) -> (ret0=bytes_read, ret1=err)
    // Opens file, stats size <= 256 KiB, maps RO VMO (page-aligned), copies min(size, out_cap), unmaps & closes BOTH vmo & fh!
    align 4
    fs_read:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, obuf @ abi.s2, ocap @ abi.s3, fh @ abi.s4, vmo_h @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fsize: u64, map_va: u64, map_len: u64, res_e: u64, copied: u64), align 16
                p_ptr = a0
                p_len = a1
                obuf = a2
                ocap = a3
                fh = 0
                vmo_h = 0
                t1 = 0
                mem64[stack + frame.map_va] = t1
                mem64[stack + frame.map_len] = t1
                mem64[stack + frame.copied] = t1

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    t1 = err.ERR_UNSUPPORTED
                    mem64[stack + frame.res_e] = t1
                    goto .cleanup
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    t1 = err.ERR_INVAL
                    mem64[stack + frame.res_e] = t1
                    goto .cleanup
                end

                a0 = sc.SYS_FILE_OPEN
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 := p_ptr
                a3 := p_len
                a4 = typ.RIGHT_READ | typ.RIGHT_INSPECT
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .cleanup
                end
                fh = r0

                a0 = sc.SYS_FILE_STAT
                a1 := fh
                addr @a2, fs_stat_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .cleanup
                end
                addr @t0, fs_stat_buf
                t1 = mem64[t0 + devt.FileStat.size_bytes]
                movi @t0, FS_MAX_FILE_BYTES
                if t1 >u t0 then
                    t1 = err.ERR_RANGE
                    mem64[stack + frame.res_e] = t1
                    goto .cleanup
                end
                mem64[stack + frame.fsize] = t1

                if t1 == 0 then
                    t1 = err.OK
                    mem64[stack + frame.res_e] = t1
                    goto .cleanup
                end
                if ocap == 0 then
                    t1 = err.OK
                    mem64[stack + frame.res_e] = t1
                    goto .cleanup
                end

                a0 = sc.SYS_FILE_AS_VMO
                a1 := fh
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    mem64[stack + frame.res_e] = r1
                    goto .cleanup
                end
                vmo_h = r0

                // Compute page-aligned mapping length for min(fsize, ocap)
                t1 = mem64[stack + frame.fsize]
                if t1 >u ocap then
                    t1 := ocap
                end
                mem64[stack + frame.copied] = t1
                a4 = t1
                movi @t0, 4095
                a4 += t0
                movi @t0, ~4095
                a4 &= t0
                mem64[stack + frame.map_len] = a4

                movi @a0, pcon.H_SLOT_SELF_SPACE
                a1 = 0
                a2 := vmo_h
                a3 = 0
                a5 = mm.VM_PROT_READ
                invoke usys.u_sys_vm_map
                if r1 ~= err.OK then
                    t0 = 0
                    mem64[stack + frame.copied] = t0
                    mem64[stack + frame.res_e] = r1
                    goto .cleanup
                end
                mem64[stack + frame.map_va] = r0

                t1 = mem64[stack + frame.copied]
                if t1 ~= 0 then
                    a0 := obuf
                    a1 = mem64[stack + frame.map_va]
                    a2 := t1
                    invoke uuser.g_memcpy
                end
                t1 = err.OK
                mem64[stack + frame.res_e] = t1

            .cleanup:
                t0 = mem64[stack + frame.map_va]
                if t0 ~= 0 then
                    a0 = sc.SYS_VM_UNMAP
                    movi @a1, pcon.H_SLOT_SELF_SPACE
                    a2 := t0
                    a3 = mem64[stack + frame.map_len]
                    invoke usys.u_syscall5
                end
                if vmo_h ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := vmo_h
                    invoke usys.u_syscall5
                end
                if fh ~= 0 then
                    a0 = sc.SYS_HANDLE_CLOSE
                    a1 := fh
                    invoke usys.u_syscall5
                end
                r0 = mem64[stack + frame.copied]
                r1 = mem64[stack + frame.res_e]
            end
            ret
        end

    // fs_write(arg0=path, arg1=plen, arg2=data, arg3=dlen) -> ret0 = err.OK (0) or negative err
    // Transactional multi-block CoW GFS write (chunks <= 4096 B, up to 256 KiB); ALWAYS aborts tx on error!
    align 4
    fs_write:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, d_ptr @ abi.s2, d_len @ abi.s3, tx_id @ abi.s4, res_e @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(off: u64, ch: u64), align 16
                p_ptr = a0
                p_len = a1
                d_ptr = a2
                d_len = a3
                tx_id = 0

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                movi @t0, FS_MAX_FILE_BYTES
                if d_len >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // 1. Begin GFS CoW transaction
                a0 = sc.SYS_FS_TX_BEGIN
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                tx_id = r0

                // 2. Stage CREATE_FILE (ERR_EXISTS is OK -> overwrite existing file!)
                addr @a0, fs_txop_buf
                a1 = 0
                a2 = devt.FsTxOp.SIZE
                invoke uuser.g_memset
                addr @t0, fs_txop_buf
                t1 = devt.FS_TX_OP_CREATE_FILE
                mem32[t0 + devt.FsTxOp.opcode]   = t1:32
                mem64[t0 + devt.FsTxOp.path_ptr] = p_ptr
                mem32[t0 + devt.FsTxOp.path_len] = p_len:32

                a0 = sc.SYS_FS_TX_STAGE
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 := tx_id
                addr @a3, fs_txop_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    t0 = err.ERR_EXISTS
                    if r1 ~= t0 then
                        res_e = r1
                        goto .abort_tx
                    end
                end

                // 3. Stage chunked WRITE_EXTENT (<= 4096 B per op; handles 0-byte truncate and >4 KiB indirect!)
                t0 = 0
                mem64[stack + frame.off] = t0
            .wr_chunk:
                t0 = mem64[stack + frame.off]
                t1 = d_len
                t1 -= t0
                movi @a0, FS_CHUNK_BYTES
                if t1 >u a0 then
                    t1 := a0
                end
                mem64[stack + frame.ch] = t1

                addr @a0, fs_txop_buf
                a1 = 0
                a2 = devt.FsTxOp.SIZE
                invoke uuser.g_memset
                addr @t0, fs_txop_buf
                t1 = devt.FS_TX_OP_WRITE_EXTENT
                mem32[t0 + devt.FsTxOp.opcode]   = t1:32
                mem64[t0 + devt.FsTxOp.path_ptr] = p_ptr
                mem32[t0 + devt.FsTxOp.path_len] = p_len:32
                t1 = mem64[stack + frame.off]
                a0 = d_ptr
                a0 += t1
                mem64[t0 + devt.FsTxOp.data_ptr] = a0
                a1 = mem64[stack + frame.ch]
                mem32[t0 + devt.FsTxOp.data_len] = a1:32
                mem32[t0 + devt.FsTxOp.file_off] = t1:32

                a0 = sc.SYS_FS_TX_STAGE
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 := tx_id
                addr @a3, fs_txop_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_e = r1
                    goto .abort_tx
                end

                t0 = mem64[stack + frame.off]
                t1 = mem64[stack + frame.ch]
                t0 += t1
                mem64[stack + frame.off] = t0
                if t0 <u d_len then
                    goto .wr_chunk
                end

                // 4. Commit on private fs_port_h & wait for terminal completion event!
                a0 = sc.SYS_FS_TX_COMMIT
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 := tx_id
                addr @t0, fs_port_h
                a3 = mem64[t0]
                a4 = 1
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_e = r1
                    goto .abort_tx
                end

                a0 = sc.SYS_PORT_WAIT
                addr @t0, fs_port_h
                a1 = mem64[t0]
                addr @a2, fs_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, fs_ev_buf
                r0:32 = mem32[t0 + ipc.PortEvent.status]
                r0 = sext32(r0)
                goto .done

            .abort_tx:
                if tx_id ~= 0 then
                    a0 = sc.SYS_FS_TX_ABORT
                    addr @t0, fs_root_h
                    a1 = mem64[t0]
                    a2 := tx_id
                    invoke usys.u_syscall5
                end
                r0 := res_e
            .done:
            end
            ret
        end

    // fs_rm(arg0=path, arg1=plen) -> ret0 = err.OK (0) or negative err
    // Transactional CoW unlink; ALWAYS aborts tx on any error path!
    align 4
    fs_rm:
        do
            let p_ptr @ abi.s0, p_len @ abi.s1, tx_id @ abi.s2, res_e @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                p_ptr = a0
                p_len = a1
                tx_id = 0

                addr @t0, fs_ready
                t0 = mem64[t0]
                if t0 == 0 then
                    r0 = err.ERR_UNSUPPORTED
                    goto .done
                end

                a0 := p_ptr
                a1 := p_len
                invoke fs_validate_path
                if r0 == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 = sc.SYS_FS_TX_BEGIN
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end
                tx_id = r0

                addr @a0, fs_txop_buf
                a1 = 0
                a2 = devt.FsTxOp.SIZE
                invoke uuser.g_memset
                addr @t0, fs_txop_buf
                t1 = devt.FS_TX_OP_UNLINK
                mem32[t0 + devt.FsTxOp.opcode]   = t1:32
                mem64[t0 + devt.FsTxOp.path_ptr] = p_ptr
                mem32[t0 + devt.FsTxOp.path_len] = p_len:32

                a0 = sc.SYS_FS_TX_STAGE
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 := tx_id
                addr @a3, fs_txop_buf
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_e = r1
                    goto .abort_tx
                end

                a0 = sc.SYS_FS_TX_COMMIT
                addr @t0, fs_root_h
                a1 = mem64[t0]
                a2 := tx_id
                addr @t0, fs_port_h
                a3 = mem64[t0]
                a4 = 2
                a5 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    res_e = r1
                    goto .abort_tx
                end

                a0 = sc.SYS_PORT_WAIT
                addr @t0, fs_port_h
                a1 = mem64[t0]
                addr @a2, fs_ev_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                addr @t0, fs_ev_buf
                r0:32 = mem32[t0 + ipc.PortEvent.status]
                r0 = sext32(r0)
                goto .done

            .abort_tx:
                if tx_id ~= 0 then
                    a0 = sc.SYS_FS_TX_ABORT
                    addr @t0, fs_root_h
                    a1 = mem64[t0]
                    a2 := tx_id
                    invoke usys.u_syscall5
                end
                r0 := res_e
            .done:
            end
            ret
        end

end
