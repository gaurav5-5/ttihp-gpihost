`default_nettype none
// ce_sramarb: fixed-priority arbiter in front of the single port of the shared slot macro.
// Class "hi" (host writes, prefetch reads) beats class "lo" (scan reads); inside a class the lower engine number wins.
// A granted request goes to the macro in the same clock; the engine sees rq_gnt for that one clock.
// Combinational; no state. The address width AW is a parameter (8: 256x32, 9: 512x32).
module ce_sramarb #(
    parameter NE = 2,
    parameter AW = 8
) (
    input  wire [NE-1:0]    rq_hi,
    input  wire [NE-1:0]    rq_lo,
    input  wire [NE-1:0]    rq_we,
    input  wire [NE*AW-1:0] rq_addr,
    input  wire [NE*32-1:0] rq_din,
    input  wire [NE*32-1:0] rq_bm,
    output reg  [NE-1:0]    gnt,
    output reg              m_men,
    output reg              m_wen,
    output reg              m_ren,
    output reg  [AW-1:0]    m_addr,
    output reg  [31:0]      m_din,
    output reg  [31:0]      m_bm
);

    integer    i;
    integer    sel;
    reg        found;

    always @* begin
        sel   = 0;
        found = 1'b0;
        gnt   = {NE{1'b0}};
        for (i = NE - 1; i >= 0; i = i - 1) begin
            if (rq_hi[i]) begin
                sel   = i;
                found = 1'b1;
            end
        end
        if (!found) begin
            for (i = NE - 1; i >= 0; i = i - 1) begin
                if (rq_lo[i]) begin
                    sel   = i;
                    found = 1'b1;
                end
            end
        end
        m_men  = found;
        m_wen  = 1'b0;
        m_ren  = 1'b0;
        m_addr = {AW{1'b0}};
        m_din  = 32'd0;
        m_bm   = 32'd0;
        if (found) begin
            gnt[sel] = 1'b1;
            m_addr   = rq_addr[sel*AW +: AW];
            m_din    = rq_din[sel*32 +: 32];
            m_bm     = rq_bm[sel*32 +: 32];
            if (rq_we[sel]) begin
                m_wen = 1'b1;
            end else begin
                m_ren = 1'b1;
            end
        end
    end

endmodule
`default_nettype wire
