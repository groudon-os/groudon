// user/lib/proto_netd.asm — Frozen netd Client Service Control Protocol (0 bytes emitted)
// Spoken over the network service ChannelEnd granted by overseer (`provide network` / `use network`).
// CONNECT returns a full-duplex ByteStream handle via GRANT_MOVE alongside NetRespHdr!

NETD_PROTO_MAGIC    = 0x4E455444            // "NETD"
NETD_PROTO_VERSION  = 1

// Request opcodes (NetReqHdr.op):
NETD_OP_CONNECT     = 1                     // connect TCP IPv4 (ip_be, port) -> moves ByteStream handle!
NETD_OP_DNS_A       = 2                     // resolve ASCII hostname payload -> returns ipv4_be in aux0
NETD_OP_SNTP_TIME   = 3                     // query Unix epoch seconds via UDP SNTP -> returns unix_sec in aux0
NETD_OP_STATUS      = 4                     // query netd link/MAC/IP status -> ASCII summary payload

struct NetReqHdr, layout=c
    magic:      u32                         // +0x00  NETD_PROTO_MAGIC
    op:         u16                         // +0x04  NETD_OP_*
    port:       u16                         // +0x06  TCP/UDP destination port (host byte order)
    ipv4_be:    u32                         // +0x08  IPv4 address in network byte order (0 for DNS/SNTP)
    req_id:     u32                         // +0x0C  caller correlation ID
end
assert NetReqHdr.SIZE == 16

struct NetRespHdr, layout=c
    magic:      u32                         // +0x00  NETD_PROTO_MAGIC
    status:     i32                         // +0x04  canonical Groudon error code (0=OK, <0=ERR_*)
    aux0:       u64                         // +0x08  ipv4_be / unix_epoch_sec / socket_id
end
assert NetRespHdr.SIZE == 16
