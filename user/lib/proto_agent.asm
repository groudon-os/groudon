// user/lib/proto_agent.asm — Frozen agent.gex <-> shell.gex Framed IPC Protocol (0 bytes emitted)
// Carries streaming AI text deltas, structured tool proposals, authorized tool results,
// and cancellation over a ChannelEnd (max 4096 B per frame = 16 B header + <= 4080 B UTF-8/JSON).

AGENT_PROTO_MAGIC     = 0x41474E54          // "AGNT"
AGENT_PROTO_VERSION   = 1
AGENT_MAX_PAYLOAD     = 4080

// Message kinds (AgentFrameHdr.kind):
AGENT_MSG_PROMPT      = 1                   // shell -> agent: user prompt UTF-8 (+ optional context JSON)
AGENT_MSG_TEXT_DELTA  = 2                   // agent -> shell: streamed assistant text chunk
AGENT_MSG_TOOL_CALL   = 3                   // agent -> shell: proposed tool call JSON {id,name,args}
AGENT_MSG_TOOL_RESULT = 4                   // shell -> agent: authorized tool result JSON {id,ok,output}
AGENT_MSG_TURN_DONE   = 5                   // agent -> shell: terminal turn completion (seq ordered!)
AGENT_MSG_CANCEL      = 6                   // shell -> agent: abort active turn / stream
AGENT_MSG_ERROR       = 7                   // agent -> shell: terminal error UTF-8 message
AGENT_MSG_SET_CONFIG  = 8                   // shell -> agent: provider/model/tools JSON config

struct AgentFrameHdr, layout=c
    magic:       u32                        // +0x00  AGENT_PROTO_MAGIC
    kind:        u16                        // +0x04  AGENT_MSG_*
    flags:       u16                        // +0x06  reserved (0)
    turn_id:     u32                        // +0x08  monotonic conversation turn correlation ID
    seq:         u32                        // +0x0C  per-turn monotonic frame sequence number
end
assert AgentFrameHdr.SIZE == 16
