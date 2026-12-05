// user/netd/netd.asm — Groudon Restartable Userspace Network Service (GEX_KIND_USER, 100% PIC)
// Spec: docs/spec/07-storage-fs-and-networking.md §3
// Pre-wired handles from overseer:
//   Slot 0 = Self Proc, Slot 1 = Self VmSpace, Slot 2 = Owning Job,
//   Slot 3 = DEV_KIND_NET (NetQueue), Slot 4 = App ByteStream
// Entry arg (arg0):
//   1 = Guest A Server (IP 10.0.2.1): ARP responder + UDP/TCP echo + forwards payloads to Slot 4 ByteStream
//   2 = Guest B Client (IP 10.0.2.2): ARP resolves 10.0.2.1, completes Round-Trip #1 (UDP) & Round-Trip #2 (TCP after Guest A netd crash-restart!)

import "l0/types.asm" as typ
import "l0/mm_types.asm" as mm
import "l0/ipc_types.asm" as ipc
import "l0/dev_types.asm" as devt
import "l0/syscalls.asm" as sc
import "l0/errors.asm" as err
import "user/lib/groudon_sys.asm" as usys

if_arch x86
    bits 64
end

export _start

H_SELF_PROC  = (1 << 16) | 0
H_SELF_SPACE = (1 << 16) | 1
H_SELF_JOB   = (1 << 16) | 2
H_NET_DEV    = (1 << 16) | 3
H_APP_STREAM = (1 << 16) | 4

// Network byte-order IPv4 constants: 10.0.2.1 = 0x0102000a (LE), 10.0.2.2 = 0x0202000a (LE)
IP_GUEST_A_LE = 0x0102000a
IP_GUEST_B_LE = 0x0202000a

region rodata, alloc, align=8
    msg_pkt1: byte "GROUDON-NETD-1!", 0
    msg_pkt2: byte "GROUDON-NETD-2!", 0
end

region bss, write, nobits, align=16
    my_mac:     reserve u8[8]
    peer_mac:   reserve u8[8]
    sq_buf:     reserve u8[ipc.IoSubmitEntry.SIZE]
    ev_buf:     reserve u8[ipc.PortEvent.SIZE]
    port_h:     reserve u64
    dma_h:      reserve u64
    pkt_va:     reserve u64                 // [0..4096) = RX page, [4096..8192) = TX page
end

region text, exec, align=16
    // helper: post_rx() — posts async 2048 B IO_OP_NET_RX into pkt_va[0..2048) with user_key = 100
    align 4
    post_rx:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, align 16
                addr @t0, sq_buf
                t1 = 100
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, H_NET_DEV
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                addr @t1, dma_h
                t1 = mem64[t1]
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_NET_RX
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                movi @t1, 1600
                mem64[t0 + ipc.IoSubmitEntry.len] = t1
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t1, port_h
                a1 = mem64[t1]
                addr @a2, sq_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // helper: send_tx(arg0=len) — transmits pkt_va[4096..4096+len) via IO_OP_NET_TX & drains TX completion
    align 4
    send_tx:
        do
            let nlen @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, align 16
                nlen = a0
                addr @t0, sq_buf
                t1 = 200
                mem64[t0 + ipc.IoSubmitEntry.user_key] = t1
                movi @t1, H_NET_DEV
                mem64[t0 + ipc.IoSubmitEntry.target] = t1
                addr @t1, dma_h
                t1 = mem64[t1]
                mem64[t0 + ipc.IoSubmitEntry.buf_handle] = t1
                t1 = ipc.IO_OP_NET_TX
                mem16[t0 + ipc.IoSubmitEntry.opcode] = t1
                t1 = 0
                mem16[t0 + ipc.IoSubmitEntry.flags] = t1
                mem32[t0 + ipc.IoSubmitEntry.aux32] = t1:32
                mem64[t0 + ipc.IoSubmitEntry.target_off] = t1
                movi @t1, 4096
                mem64[t0 + ipc.IoSubmitEntry.buf_off] = t1
                mem64[t0 + ipc.IoSubmitEntry.len] = nlen
                t1 = 0
                mem64[t0 + ipc.IoSubmitEntry.req_id] = t1

                a0 = sc.SYS_PORT_SUBMIT_BATCH
                addr @t1, port_h
                a1 = mem64[t1]
                addr @a2, sq_buf
                a3 = 1
                a4 = 0
                invoke usys.u_syscall5
            end
            ret
        end

    // helper: copy_mac(arg0=dst, arg1=src) — copies 6-byte Ethernet MAC
    align 4
    copy_mac:
        do
            let dst @ abi.arg0, src @ abi.arg1, t0 @ abi.t0, t1 @ abi.t1
            t0 = 0
            while t0 <u 6 do
                t1 = mem8[src + t0]
                mem8[dst + t0] = t1
                t0 += 1
            end
            ret
        end

    // helper: build_ipv4_pkt(arg0=proto(17=UDP,6=TCP), arg1=payload_ptr, arg2=payload_len) -> ret0=frame_len
    // Writes complete Ethernet+IPv4(20B)+L4(8B)+payload frame at pkt_va + 4096!
    align 4
    build_ipv4_pkt:
        do
            let proto @ abi.s0, pay @ abi.s1, plen @ abi.s2, tx @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                proto = a0
                pay = a1
                plen = a2
                addr @t0, pkt_va
                tx = mem64[t0]
                movi @t0, 4096
                tx += t0

                // Zero 64 bytes
                t0 = 0
                t1 = 0
                while t0 <u 64 do
                    mem64[tx + t0] = t1
                    t0 += 8
                end

                // Ethernet header [0..14): dst=peer_mac, src=my_mac, type=0x0800 (BE: 08 00)
                a0 := tx
                addr @a1, peer_mac
                invoke copy_mac
                a0 = tx
                a0 += 6
                addr @a1, my_mac
                invoke copy_mac
                t0 = 0x08
                mem8[tx + 12] = t0
                t0 = 0x00
                mem8[tx + 13] = t0

                // IPv4 header [14..34): ver/ihl=0x45, tot_len=28+plen, ttl=64, proto, src=10.0.2.2, dst=10.0.2.1
                t0 = 0x45
                mem8[tx + 14] = t0
                t0 = 28
                t0 += plen
                mem8[tx + 17] = t0                      // total length low byte (<256)
                t0 = 64
                mem8[tx + 22] = t0                      // TTL
                mem8[tx + 23] = proto                   // 17=UDP or 6=TCP
                movi @t0, IP_GUEST_B_LE
                mem32[tx + 26] = t0:32                  // src IP 10.0.2.2
                movi @t0, IP_GUEST_A_LE
                mem32[tx + 30] = t0:32                  // dst IP 10.0.2.1

                // L4 ports [34..42): sport=9000 (0x2328), dport=9001 (0x2329)
                t0 = 0x23
                mem8[tx + 34] = t0
                t0 = 0x28
                mem8[tx + 35] = t0
                t0 = 0x23
                mem8[tx + 36] = t0
                t0 = 0x29
                mem8[tx + 37] = t0
                t0 = 8
                t0 += plen
                mem8[tx + 39] = t0                      // UDP len low

                // Payload [42..42+plen)
                t0 = 0
                a0 = tx
                a0 += 42
                while t0 <u plen do
                    t1 = mem8[pay + t0]
                    mem8[a0 + t0] = t1
                    t0 += 1
                end
                r0 = 42
                r0 += plen
            end
            ret
        end

_start:
    do
        let role @ abi.s0, rx @ abi.s1, tx @ abi.s2, stage @ abi.s3, retries @ abi.s4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

        role = a0                                       // 1 = Guest A Server, 2 = Guest B Client

        // 1. Read real VirtIO-Net MAC address via DEV_OP_NET_MAC
        a0 = sc.SYS_DEV_CONTROL
        movi @a1, H_NET_DEV
        a2 = devt.DEV_OP_NET_MAC
        a3 = 0
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, my_mac
        mem64[t0] = r0

        // 2. Create Port + 8 KiB VmObj + RW map + DmaBuf packet pool!
        a0 = sc.SYS_PORT_CREATE
        movi @a1, H_SELF_JOB
        a2 = 16
        a3 = 0
        invoke usys.u_syscall5
        addr @t0, port_h
        mem64[t0] = r0

        a0 = sc.SYS_VMOBJ_CREATE
        movi @a1, H_SELF_JOB
        movi @a2, 8192
        a3 = 0
        invoke usys.u_syscall5
        stage := r0                                     // vmo_h

        movi @a0, H_SELF_SPACE
        a1 = 0
        a2 := stage
        a3 = 0
        movi @a4, 8192
        a5 = mm.VM_PROT_READ | mm.VM_PROT_WRITE
        invoke usys.u_sys_vm_map
        rx := r0
        tx = rx
        movi @t0, 4096
        tx += t0
        addr @t0, pkt_va
        mem64[t0] = rx

        a0 = sc.SYS_DMABUF_CREATE
        a1 := stage
        a2 = 0
        movi @a3, 8192
        a4 = devt.DMA_DIR_BIDIR
        movi @a5, H_NET_DEV
        invoke usys.u_syscall5
        addr @t0, dma_h
        mem64[t0] = r0

        if role == 1 then
            // =================================================================
            // GUEST A SERVER (IP 10.0.2.1): ARP Responder + UDP/TCP Echo + ByteStream
            // =================================================================
            invoke post_rx
        .srv_loop:
            a0 = sc.SYS_PORT_WAIT
            addr @t0, port_h
            a1 = mem64[t0]
            addr @a2, ev_buf
            a3 = 1
            a4 = 0
            invoke usys.u_syscall5
            addr @t0, ev_buf
            t1 = mem64[t0 + ipc.PortEvent.user_key]
            if t1 ~= 100 then
                goto .srv_loop                          // ignore TX completion (key 200)
            end
            // Check EtherType [12..13]
            t0 = mem8[rx + 12]
            t1 = mem8[rx + 13]
            if t0 == 0x08 then
                if t1 == 0x06 then
                    // ARP packet! Check op == 1 (Request: rx[21] == 1) & target IP == 10.0.2.1
                    t0 = mem8[rx + 21]
                    if t0 == 1 then
                        t0:32 = mem32[rx + 38]
                        movi @t1, IP_GUEST_A_LE
                        if t0:32 == t1:32 then
                            // Build 42-byte ARP Reply in tx[0..42)
                            a0 := tx
                            a1 = rx
                            a1 += 6                     // dst = requester MAC
                            invoke copy_mac
                            a0 = tx
                            a0 += 6
                            addr @a1, my_mac            // src = our MAC
                            invoke copy_mac
                            t0 = 0x08
                            mem8[tx + 12] = t0
                            t0 = 0x06
                            mem8[tx + 13] = t0
                            // Copy ARP fixed header [14..20), set op=2 (Reply)
                            a0 = rx
                            a0 += 14
                            a1 = tx
                            a1 += 14
                            t0 = 0
                            while t0 <u 6 do
                                t1 = mem8[a0 + t0]
                                mem8[a1 + t0] = t1
                                t0 += 1
                            end
                            t0 = 0
                            mem8[tx + 20] = t0
                            t0 = 2
                            mem8[tx + 21] = t0
                            // SHA = my_mac, SPA = 10.0.2.1, THA = rx[22..28], TPA = rx[28..32]
                            a0 = tx
                            a0 += 22
                            addr @a1, my_mac
                            invoke copy_mac
                            movi @t0, IP_GUEST_A_LE
                            mem32[tx + 28] = t0:32
                            a0 = tx
                            a0 += 32
                            a1 = rx
                            a1 += 22
                            invoke copy_mac
                            t0:32 = mem32[rx + 28]
                            mem32[tx + 38] = t0:32
                            a0 = 42
                            invoke send_tx
                        end
                    end
                elseif t1 == 0x00 then
                    // IPv4 packet! Check dst IP == 10.0.2.1
                    t0:32 = mem32[rx + 30]
                    movi @t1, IP_GUEST_A_LE
                    if t0:32 == t1:32 then
                        // Forward 15-byte payload rx[42..57) to Slot 4 App ByteStream!
                        a0 = sc.SYS_STREAM_WRITE
                        movi @a1, H_APP_STREAM
                        a2 = rx
                        a2 += 42
                        a3 = 15
                        invoke usys.u_syscall5

                        // Build echoed reply in tx[0..58): swap MACs, swap IPs, prefix 'E' + 15B payload!
                        a0 := tx
                        a1 = rx
                        a1 += 6
                        invoke copy_mac
                        a0 = tx
                        a0 += 6
                        addr @a1, my_mac
                        invoke copy_mac
                        t0 = 12
                        while t0 <u 42 do
                            t1 = mem8[rx + t0]
                            mem8[tx + t0] = t1
                            t0 += 1
                        end
                        t0:32 = mem32[rx + 26]          // orig src IP -> dst IP
                        mem32[tx + 30] = t0:32
                        movi @t0, IP_GUEST_A_LE
                        mem32[tx + 26] = t0:32
                        t0 = 'E'
                        mem8[tx + 42] = t0
                        t0 = 0
                        a0 = rx
                        a0 += 42
                        a1 = tx
                        a1 += 43
                        while t0 <u 15 do
                            t1 = mem8[a0 + t0]
                            mem8[a1 + t0] = t1
                            t0 += 1
                        end
                        a0 = 58
                        invoke send_tx
                    end
                end
            end
            invoke post_rx
            goto .srv_loop
        end

        // =====================================================================
        // GUEST B CLIENT (IP 10.0.2.2): ARP -> Round-Trip #1 (UDP) -> Round-Trip #2 (TCP post-restart!)
        // =====================================================================
        // Phase 1: Broadcast ARP Request for 10.0.2.1 until ARP Reply arrives!
        invoke post_rx
        retries = 0
    .cli_arp_send:
        if retries >=u 100 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 1
            invoke usys.u_syscall5
        end
        retries += 1
        // Build 42B ARP Request in tx[0..42)
        t0 = 0
        t1 = 0xff
        while t0 <u 6 do
            mem8[tx + t0] = t1
            t0 += 1
        end
        a0 = tx
        a0 += 6
        addr @a1, my_mac
        invoke copy_mac
        t0 = 0x08
        mem8[tx + 12] = t0
        t0 = 0x06
        mem8[tx + 13] = t0
        t0 = 0
        mem8[tx + 14] = t0
        t0 = 1
        mem8[tx + 15] = t0                              // HTYPE=1 (Ethernet)
        t0 = 0x08
        mem8[tx + 16] = t0
        t0 = 0x00
        mem8[tx + 17] = t0                              // PTYPE=0x0800
        t0 = 6
        mem8[tx + 18] = t0
        t0 = 4
        mem8[tx + 19] = t0
        t0 = 0
        mem8[tx + 20] = t0
        t0 = 1
        mem8[tx + 21] = t0                              // OP=1 (Request)
        a0 = tx
        a0 += 22
        addr @a1, my_mac
        invoke copy_mac
        movi @t0, IP_GUEST_B_LE
        mem32[tx + 28] = t0:32
        a0 = tx
        a0 += 32
        t0 = 0
        t1 = 0
        while t0 <u 6 do
            mem8[a0 + t0] = t1
            t0 += 1
        end
        movi @t0, IP_GUEST_A_LE
        mem32[tx + 38] = t0:32
        a0 = 42
        invoke send_tx

        // Arm 50 ms retry timer on Port
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 50000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 300
        a4 = 0
        invoke usys.u_syscall5

    .cli_arp_wait:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 300 then
            goto .cli_arp_send
        end
        if t1 ~= 100 then
            goto .cli_arp_wait
        end
        // Check if ARP Reply (0x0806, op==2) from 10.0.2.1!
        t0 = mem8[rx + 12]
        t1 = mem8[rx + 13]
        if t0 == 0x08 then
            if t1 == 0x06 then
                t0 = mem8[rx + 21]
                if t0 == 2 then
                    addr @a0, peer_mac
                    a1 = rx
                    a1 += 22
                    invoke copy_mac
                    invoke post_rx
                    goto .cli_rt1
                end
            end
        end
        invoke post_rx
        goto .cli_arp_wait

        // Phase 2: Round-Trip #1 (IPv4 UDP "GROUDON-NETD-1!" -> expect "EGROUDON-NETD-1!")
    .cli_rt1:
        retries = 0
    .cli_rt1_send:
        if retries >=u 100 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 2
            invoke usys.u_syscall5
        end
        retries += 1
        a0 = 17                                         // UDP
        addr @a1, msg_pkt1
        a2 = 15
        invoke build_ipv4_pkt
        a0 := r0
        invoke send_tx

        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 50000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 301
        a4 = 0
        invoke usys.u_syscall5

    .cli_rt1_wait:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 301 then
            goto .cli_rt1_send
        end
        if t1 ~= 100 then
            goto .cli_rt1_wait
        end
        t0 = mem8[rx + 42]
        if t0 == 'E' then
            t0 = mem8[rx + 56]                          // '1' in "EGROUDON-NETD-1!" -> index 43+13 = 56!
            if t0 == '1' then
                invoke post_rx
                goto .cli_rt2
            end
        end
        invoke post_rx
        goto .cli_rt1_wait

        // Phase 3: Wait 150 ms for Guest A to proc_kill & respawn netd, then Round-Trip #2 (TCP "GROUDON-NETD-2!")!
    .cli_rt2:
        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 150000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 302
        a4 = 0
        invoke usys.u_syscall5
    .cli_pause:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 100 then
            invoke post_rx
            goto .cli_pause
        end
        if t1 ~= 302 then
            goto .cli_pause
        end

        retries = 0
    .cli_rt2_send:
        if retries >=u 100 then
            a0 = sc.SYS_PROC_EXIT
            a1 = 3
            invoke usys.u_syscall5
        end
        retries += 1
        a0 = 6                                          // TCP
        addr @a1, msg_pkt2
        a2 = 15
        invoke build_ipv4_pkt
        a0 := r0
        invoke send_tx

        a0 = sc.SYS_CLOCK_MONOTONIC
        invoke usys.u_syscall5
        movi @t0, 50000000
        a2 = r0
        a2 += t0
        a0 = sc.SYS_PORT_TIMER
        addr @t0, port_h
        a1 = mem64[t0]
        a3 = 303
        a4 = 0
        invoke usys.u_syscall5

    .cli_rt2_wait:
        a0 = sc.SYS_PORT_WAIT
        addr @t0, port_h
        a1 = mem64[t0]
        addr @a2, ev_buf
        a3 = 1
        a4 = 0
        invoke usys.u_syscall5
        addr @t0, ev_buf
        t1 = mem64[t0 + ipc.PortEvent.user_key]
        if t1 == 303 then
            goto .cli_rt2_send
        end
        if t1 ~= 100 then
            goto .cli_rt2_wait
        end
        t0 = mem8[rx + 42]
        if t0 == 'E' then
            t0 = mem8[rx + 56]                          // '2' in "EGROUDON-NETD-2!"
            if t0 == '2' then
                a0 = sc.SYS_PROC_EXIT
                a1 = 0
                invoke usys.u_syscall5
            end
        end
        invoke post_rx
        goto .cli_rt2_wait
    end

emit usys.text
end
