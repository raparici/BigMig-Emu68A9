// TAG_RAM: where stage A keeps its tags.
//   0 = registers, read through LINES-way multiplexers (the cache as before).
//   1 = block RAM: two true-dual-port copies of { valid, epoch, tag } x LINES, port A shared by the write and one
//       tap's read, port B the other tap's read.  One more stage: A1 (the quad looked up) is loaded from the input
//       FIFO's head (A0), whose line indices are read EVERY clock, so the read A1 uses sees every earlier fill.
//       A move never shares a clock with a write: read-during-write values are never used.  A1 applies its own
//       fills to the tags it holds.  Invalidate moves the epoch on and sweeps one entry a clock (an epoch comes
//       back only after LINES invalidate clocks, by when the sweep has cleared every older entry); reset sweeps
//       all LINES entries before stage A starts.  The same command stream as TAG_RAM 0, one clock more latency.
//   ramstyle "M10K" (Cyclone V), as for bank0 / bank1.
//
// TEXID_W: lines kept across texture binds.
//   0 = the tags are the line's virtual texture address: the caller flushes at every bind.
//   > 0 = every tag also carries tex_id (the bound texture's memory) and a line's index is its address's low bits
//       XOR tex_id's low bits, so a line hits only for the texture that filled it.  tex_id may change only while
//       the cache is idle.
module TexQuadCache #(
    parameter TEXEL_WIDTH = 16,
    parameter DATA_WIDTH = 32,
    parameter ID_WIDTH = 4,
    parameter TEX_ADDR_WIDTH = 17,
    parameter ADDR_WIDTH = TEX_ADDR_WIDTH + 1,  // byte addresses
    parameter CACHE_SIZE = 1024,
    parameter LINE_SIZE = 32,
    parameter CREDITS = 8,                      // line fills issued and not yet written
    parameter CMDQ_LG = 5,                      // run-ahead: commands between stage A and stage B
    parameter TAG_RAM = 0,                      // stage A's tags: 0 = registers, 1 = block RAM (see above)
    parameter TEXID_W = 0                       // the texture's identity in every tag (0 = none; see above)
)
(
    input  wire                             aclk,
    input  wire                             resetn,
    input  wire                             invalidate,
    input  wire [((TEXID_W > 0) ? TEXID_W : 1) - 1 : 0] tex_id,     // TEXID_W > 0 only
    input  wire                             enable,
    input  wire                             nearest,

    input  wire                             s_tr_valid,
    output wire                             s_tr_ready,
    input  wire [TEX_ADDR_WIDTH - 1 : 0]    s_tr_addr_00,
    input  wire [TEX_ADDR_WIDTH - 1 : 0]    s_tr_addr_01,
    input  wire [TEX_ADDR_WIDTH - 1 : 0]    s_tr_addr_10,
    input  wire [TEX_ADDR_WIDTH - 1 : 0]    s_tr_addr_11,

    output wire                             m_tr_valid,
    input  wire                             m_tr_ready,
    output wire [TEXEL_WIDTH - 1 : 0]       m_tr_texel_00,
    output wire [TEXEL_WIDTH - 1 : 0]       m_tr_texel_01,
    output wire [TEXEL_WIDTH - 1 : 0]       m_tr_texel_10,
    output wire [TEXEL_WIDTH - 1 : 0]       m_tr_texel_11,
    output wire [ 3 : 0]                    m_tr_used,      // simulation trace only

    output wire [ID_WIDTH - 1 : 0]          m_axi_arid,
    output reg  [ADDR_WIDTH - 1 : 0]        m_axi_araddr,
    output wire [ 7 : 0]                    m_axi_arlen,
    output wire [ 2 : 0]                    m_axi_arsize,
    output wire [ 1 : 0]                    m_axi_arburst,
    output wire                             m_axi_arlock,
    output wire [ 3 : 0]                    m_axi_arcache,
    output wire [ 2 : 0]                    m_axi_arprot,
    output reg                              m_axi_arvalid,
    input  wire                             m_axi_arready,

    input  wire [ID_WIDTH - 1 : 0]          m_axi_rid,
    input  wire [DATA_WIDTH - 1 : 0]        m_axi_rdata,
    input  wire [ 1 : 0]                    m_axi_rresp,
    input  wire                             m_axi_rlast,
    input  wire                             m_axi_rvalid,
    output wire                             m_axi_rready
);
    localparam TPL      = (LINE_SIZE * 8) / TEXEL_WIDTH;       // texels a line (16)
    localparam OFF_W    = $clog2(TPL);                         // 4
    localparam LINES    = CACHE_SIZE / LINE_SIZE;              // 32
    localparam IDX_W    = $clog2(LINES);                       // 5
    localparam LADDR_W  = TEX_ADDR_WIDTH - OFF_W;              // line address (texel address >> OFF_W)
    localparam TAG_W    = LADDR_W - IDX_W;
    localparam KTAG_W   = TAG_W + TEXID_W;                     // a stored tag: { texture, the address's tag }
    localparam WA_W     = IDX_W + OFF_W - 1;                   // word address inside a bank
    localparam WORDS    = 1 << WA_W;                           // texels a bank (256)
    localparam BEATS    = (LINE_SIZE * 8) / DATA_WIDTH;        // 8 at 32 bits, 4 at 64
    localparam BEAT_W   = (BEATS > 1) ? $clog2(BEATS) : 1;
    localparam integer LAST_BEAT_I = BEATS - 1;
    localparam [BEAT_W - 1 : 0] LAST_BEAT = LAST_BEAT_I[BEAT_W - 1 : 0];
    localparam TPB      = DATA_WIDTH / TEXEL_WIDTH;            // texels a beat
    localparam WPB      = TPB / 2;                             // words a bank a beat (1 or 2)
    localparam RQ_LG    = $clog2(CREDITS * BEATS);
    localparam CMD_FILL = 1'b1;
    localparam CMD_READ = 1'b0;
    // command: { type, used[3:0], 4 x { bank, word } }  (a FILL carries its line index in the low bits)
    localparam CMD_W    = 1 + 4 + 4 * (1 + WA_W);

    localparam credLimit = CREDITS;
    assign m_axi_arid    = 0;
    assign m_axi_arlen   = BEATS[7 : 0] - 8'd1;
    localparam integer AR_SIZE_I = $clog2(DATA_WIDTH / 8);
    localparam [2 : 0] AR_SIZE = AR_SIZE_I[2 : 0];
    assign m_axi_arsize  = AR_SIZE;
    assign m_axi_arburst = 2'b01;
    assign m_axi_arlock  = 0;
    assign m_axi_arcache = 0;
    assign m_axi_arprot  = 0;

    // ------------------------------------------------------------------------------------------------
    // input FIFO (2 entries): s_tr_ready depends only on a register
    // ------------------------------------------------------------------------------------------------
    localparam IN_W = 4 * TEX_ADDR_WIDTH + 2;
    reg  [IN_W - 1 : 0]     inQ [0 : 1];
    reg  [ 1 : 0]           inCnt;
    reg                     inWr, inRd;
    assign s_tr_ready = inCnt != 2;
    wire                    inPush = s_tr_valid && s_tr_ready;
    // the quad stage A looks up, and the FIFO's pop: TAG_RAM 0 = the FIFO's head, popped by its READ;
    // TAG_RAM 1 = A1, a register loaded from the head (driven in g_tags below)
    wire                    curV;
    wire [IN_W - 1 : 0]     cur;
    wire                    inPop;
    wire [TEX_ADDR_WIDTH - 1 : 0] curA [0 : 3];
    assign curA[0] = cur[0 * TEX_ADDR_WIDTH +: TEX_ADDR_WIDTH];
    assign curA[1] = cur[1 * TEX_ADDR_WIDTH +: TEX_ADDR_WIDTH];
    assign curA[2] = cur[2 * TEX_ADDR_WIDTH +: TEX_ADDR_WIDTH];
    assign curA[3] = cur[3 * TEX_ADDR_WIDTH +: TEX_ADDR_WIDTH];
    wire                    curNearest = cur[4 * TEX_ADDR_WIDTH + 0];
    wire                    curEnable  = cur[4 * TEX_ADDR_WIDTH + 1];
    wire [ 3 : 0]           used = !curEnable ? 4'b0000 : (curNearest ? 4'b0001 : 4'b1111);

    // ------------------------------------------------------------------------------------------------
    // stage A: tags, fills, commands
    // ------------------------------------------------------------------------------------------------
    wire [LADDR_W - 1 : 0]  la  [0 : 3];
    wire [IDX_W - 1 : 0]    idx [0 : 3];
    wire [KTAG_W - 1 : 0]   tag [0 : 3];
    wire [ 3 : 0]           miss;                       // driven in g_tags (TAG_RAM 0 or 1)
    wire [IDX_W - 1 : 0]    idxMix;                     // the texture's index offset (0 without TEXID_W)
    genvar g;
    generate
        if (TEXID_W > 0)
        begin : g_texid
            // the index offset: tex_id's low bits, folded when tex_id is narrower than an index
            if (TEXID_W >= IDX_W) begin : g_wide
                assign idxMix = tex_id[0 +: IDX_W];
            end else begin : g_narrow
                assign idxMix = { { (IDX_W - TEXID_W) { 1'b0 } }, tex_id };
            end
        end
        else
        begin : g_notexid
            assign idxMix = { IDX_W { 1'b0 } };
        end
        for (g = 0; g < 4; g = g + 1)
        begin : g_tap
            assign la[g]   = curA[g][OFF_W +: LADDR_W];
            assign idx[g]  = la[g][0 +: IDX_W] ^ idxMix;
            if (TEXID_W > 0) begin : g_kt
                assign tag[g] = { tex_id, la[g][IDX_W +: TAG_W] };
            end else begin : g_t
                assign tag[g] = la[g][IDX_W +: TAG_W];
            end
        end
    endgenerate
    wire [ 1 : 0]           first = miss[0] ? 2'd0 : miss[1] ? 2'd1 : miss[2] ? 2'd2 : 2'd3;

    reg  [CMD_W - 1 : 0]    cq [0 : (1 << CMDQ_LG) - 1];
    reg  [CMDQ_LG : 0]      cqWr, cqRd;
    wire [CMDQ_LG : 0]      cqCount = cqWr - cqRd;         // pointer width: a wrapped difference
    wire                    cqFull = cqCount == (1 << CMDQ_LG);
    wire                    cqEmpty = cqWr == cqRd;
    reg  [15 : 0]           cred;
    wire                    fillDone;
    wire                    arFree = !m_axi_arvalid || m_axi_arready;
    wire                    issueFill = curV && (miss != 0) && !cqFull && (cred < credLimit) && arFree && !invalidate;
    wire                    pushRead  = curV && (miss == 0) && !cqFull && !invalidate;

    wire [CMD_W - 1 : 0]    readCmd = { CMD_READ, used,
                                        curA[3][0], idx[3], curA[3][1 +: OFF_W - 1],
                                        curA[2][0], idx[2], curA[2][1 +: OFF_W - 1],
                                        curA[1][0], idx[1], curA[1][1 +: OFF_W - 1],
                                        curA[0][0], idx[0], curA[0][1 +: OFF_W - 1] };
    wire [CMD_W - 1 : 0]    fillCmd = { CMD_FILL, { (CMD_W - 1 - IDX_W) { 1'b0 } }, idx[first] };

    always @(posedge aclk)
    begin
        if (!resetn)
        begin
            inCnt <= 0; inWr <= 0; inRd <= 0;
            cqWr <= 0; cred <= 0;
                                                      // a second driver Quartus refuses (Error 10028); Verilator took it
            m_axi_arvalid <= 1'b0;
        end
        else
        begin
            // input FIFO
            if (inPush)
            begin
                inQ[inWr] <= { enable, nearest, s_tr_addr_11, s_tr_addr_10, s_tr_addr_01, s_tr_addr_00 };
                inWr <= !inWr;
            end
            if (inPop) inRd <= !inRd;
            inCnt <= inCnt + (inPush ? 2'd1 : 2'd0) - (inPop ? 2'd1 : 2'd0);

            // AR channel (the tags a fill writes: g_tags)
            if (m_axi_arvalid && m_axi_arready) m_axi_arvalid <= 1'b0;
            if (issueFill)
            begin
                m_axi_arvalid <= 1'b1;
                m_axi_araddr  <= { la[first], { (OFF_W + 1) { 1'b0 } } };
            end
            cred <= cred + (issueFill ? 16'd1 : 16'd0) - (fillDone ? 16'd1 : 16'd0);

            // commands
            if (issueFill)
            begin
                cq[cqWr[CMDQ_LG - 1 : 0]] <= fillCmd;
                cqWr <= cqWr + 1;
            end
            else
            if (pushRead)
            begin
                cq[cqWr[CMDQ_LG - 1 : 0]] <= readCmd;
                cqWr <= cqWr + 1;
            end
        end
    end

    // ------------------------------------------------------------------------------------------------
    // stage A's tags (TAG_RAM: see the header)
    // ------------------------------------------------------------------------------------------------
    generate
    if (TAG_RAM == 0)
    begin : g_tags
        // registers: the FIFO's head is looked up through LINES-way multiplexers, a fill writes its tag at once
        reg                     tV [0 : LINES - 1];
        reg  [KTAG_W - 1 : 0]   tT [0 : LINES - 1];
        integer i;
        for (g = 0; g < 4; g = g + 1)
        begin : g_hit
            assign miss[g] = used[g] && !(tV[idx[g]] && (tT[idx[g]] == tag[g]));
        end
        assign curV  = inCnt != 0;
        assign cur   = inQ[inRd];
        assign inPop = pushRead;
        always @(posedge aclk)
        begin
            if (!resetn)
                for (i = 0; i < LINES; i = i + 1) tV[i] <= 1'b0;
            else
            begin
                if (issueFill)
                begin
                    tV[idx[first]] <= 1'b1;
                    tT[idx[first]] <= tag[first];
                end
                if (invalidate)
                    for (i = 0; i < LINES; i = i + 1) tV[i] <= 1'b0;
            end
        end
    end
    else
    begin : g_tags
        // block RAM: A0 = the FIFO's head, A1 = the quad looked up
        localparam EP_W = IDX_W;                        // the epoch: comes back after 2^EP_W = LINES invalidate clocks
        localparam TE_W = 1 + EP_W + KTAG_W;            // an entry: { valid, epoch, tag }
        integer k;
        reg                     a1V;                    // A1 holds a quad
        reg                     a1First;                // A1's first clock: its tags are this clock's RAM reads
        reg  [IN_W - 1 : 0]     a1Q;
        wire                    a1Move;                 // A0 -> A1 at this clock's edge
        reg  [EP_W - 1 : 0]     ep;
        reg                     swBusy;                 // the reset sweep (LINES clocks)
        reg  [IDX_W - 1 : 0]    swPtr;
        wire                    swWe;                   // a sweep write: reset, or one entry a clock of invalidate
        wire                    tWe;
        wire [IDX_W - 1 : 0]    tWa;
        wire [TE_W - 1 : 0]     tWd;
        wire [IN_W - 1 : 0]     hq;                     // A0
        wire [IDX_W - 1 : 0]    hIdx [0 : 3];           // A0's line indices: the RAMs' read addresses, every clock
        wire [TE_W - 1 : 0]     tq   [0 : 3];           // the reads, in tap order
        reg                     hV [0 : 3];             // A1's tags after its first clock
        reg  [KTAG_W - 1 : 0]   hT [0 : 3];
        wire                    tv [0 : 3];             // A1's tags this clock
        wire [KTAG_W - 1 : 0]   tt [0 : 3];
        wire                    fwd [0 : 3];            // the tap is on the line index A1 fills this clock

        // a move never shares a clock with a write: a fill keeps A1 (issueFill excludes pushRead), and an
        // invalidate or the reset sweep stops every move
        assign a1Move = (inCnt != 0) && (!a1V || pushRead) && !invalidate && !swBusy;
        assign curV   = a1V;
        assign cur    = a1Q;
        assign inPop  = a1Move;
        assign swWe   = swBusy || invalidate;
        assign tWe    = swWe || issueFill;             // issueFill excludes invalidate, and needs A1 (none while sweeping)
        assign tWa    = swWe ? swPtr : idx[first];
        assign tWd    = swWe ? { TE_W { 1'b0 } } : { 1'b1, ep, tag[first] };
        assign hq     = inQ[inRd];

        for (g = 0; g < 4; g = g + 1)
        begin : g_hit
            assign hIdx[g] = hq[g * TEX_ADDR_WIDTH + OFF_W +: IDX_W] ^ idxMix;
            assign tv[g]   = a1First ? (tq[g][TE_W - 1] && (tq[g][KTAG_W +: EP_W] == ep)) : hV[g];
            assign tt[g]   = a1First ? tq[g][0 +: KTAG_W] : hT[g];
            assign miss[g] = used[g] && !(tv[g] && (tt[g] == tag[g]));
            assign fwd[g]  = issueFill && (idx[g] == idx[first]);
        end

        // two true-dual-port copies, two taps each: port A = the write, or tap 2c's read; port B = tap 2c+1's read.
        // The memory is TexQuadCacheTagCopy's (below), at module scope: Quartus 17 drops the ramstyle of a memory
        // declared inside this generate loop (each copy then splits into two simple-dual-port RAMs).
        for (g = 0; g < 2; g = g + 1)
        begin : g_copy
            wire [TE_W - 1 : 0]     qA, qB;
            wire [IDX_W - 1 : 0]    aA;
            wire                    rdEn;
            assign aA = tWe ? tWa : hIdx[2 * g];        // one address a port (Quartus Info 276012)
            assign rdEn = 1'b1;
            TexQuadCacheTagCopy #(.AW(IDX_W), .DW(TE_W)) tc (
                .clk(aclk), .we(tWe), .aA(aA), .d(tWd), .aB(hIdx[2 * g + 1]), .rdEn(rdEn), .qA(qA), .qB(qB));
            assign tq[2 * g]     = qA;
            assign tq[2 * g + 1] = qB;
        end

        always @(posedge aclk)
        begin
            if (!resetn)
            begin
                a1V <= 1'b0; a1First <= 1'b0;
                ep <= 0; swBusy <= 1'b1; swPtr <= 0;
                for (k = 0; k < 4; k = k + 1) hV[k] <= 1'b0;
            end
            else
            begin
                if (a1Move) a1V <= 1'b1;
                else if (pushRead) a1V <= 1'b0;
                a1First <= a1Move;
                // A1's tags: carried, its own fill applied (every tap on that line index), cleared by invalidate
                for (k = 0; k < 4; k = k + 1)
                begin
                    hV[k] <= !invalidate && (fwd[k] || tv[k]);
                    hT[k] <= fwd[k] ? tag[first] : tt[k];
                end
                if (invalidate) ep <= ep + 1'b1;
                if (swWe) swPtr <= swPtr + 1'b1;
                if (swBusy && (&swPtr)) swBusy <= 1'b0;     // the last entry (LINES = 2^IDX_W)
            end
            if (a1Move) a1Q <= hq;
        end
    end
    endgenerate

    // ------------------------------------------------------------------------------------------------
    // R FIFO: CREDITS lines of beats (show-ahead)
    // ------------------------------------------------------------------------------------------------
    reg  [DATA_WIDTH - 1 : 0]   rq [0 : (1 << RQ_LG) - 1];
    reg  [RQ_LG : 0]            rqWr, rqRd;
    wire                        rqEmpty = rqWr == rqRd;
    wire [RQ_LG : 0]            rqCount = rqWr - rqRd;
    wire                        rqFull = rqCount == (1 << RQ_LG);
    assign m_axi_rready = !rqFull;
    wire [DATA_WIDTH - 1 : 0]   rqHead = rq[rqRd[RQ_LG - 1 : 0]];

    // ------------------------------------------------------------------------------------------------
    // stage B: in-order fills and quad reads; two banks, two ports each
    // ------------------------------------------------------------------------------------------------
    wire [CMD_W - 1 : 0]    cmd = cq[cqRd[CMDQ_LG - 1 : 0]];
    wire                    cmdFill = !cqEmpty && (cmd[CMD_W - 1] == CMD_FILL);
    wire                    cmdRead = !cqEmpty && (cmd[CMD_W - 1] == CMD_READ);
    reg  [BEAT_W - 1 : 0]   fBeat;
    reg  [ 2 : 0]           outCnt;
    reg                     rdPend;
    wire                    outSpace = ({ 1'b0, outCnt } + { 3'b0, rdPend }) <= 4'd2;

    wire                    doFill = cmdFill && !rqEmpty;
    wire [IDX_W - 1 : 0]    fillIdx = cmd[0 +: IDX_W];
    wire                    doRead = cmdRead && outSpace;
    assign fillDone = doFill && (fBeat == LAST_BEAT);

    // the quad's taps
    wire [ 3 : 0]           rUsed = cmd[CMD_W - 2 -: 4];
    wire                    tb [0 : 3];
    wire [WA_W - 1 : 0]     tw [0 : 3];
    generate
        for (g = 0; g < 4; g = g + 1)
        begin : g_rtap
            assign tb[g] = cmd[g * (1 + WA_W) + WA_W];
            assign tw[g] = cmd[g * (1 + WA_W) +: WA_W];
        end
    endgenerate

    // per bank: port A = the first used tap in the bank, port B = the first used tap with another word
    reg                     pAv [0 : 1];
    reg  [WA_W - 1 : 0]     pAw [0 : 1];
    reg                     pBv [0 : 1];
    reg  [WA_W - 1 : 0]     pBw [0 : 1];
    reg                     selB [0 : 3];
    reg                     conflict3;
    integer cb, ct;
    always @(*)
    begin
        conflict3 = 1'b0;
        for (cb = 0; cb < 2; cb = cb + 1)
        begin
            pAv[cb] = 1'b0; pAw[cb] = 0; pBv[cb] = 1'b0; pBw[cb] = 0;
            for (ct = 0; ct < 4; ct = ct + 1)
            begin
                if (rUsed[ct] && (tb[ct] == cb[0]))
                begin
                    if (!pAv[cb]) begin pAv[cb] = 1'b1; pAw[cb] = tw[ct]; end
                    else if (tw[ct] != pAw[cb])
                    begin
                        if (!pBv[cb]) begin pBv[cb] = 1'b1; pBw[cb] = tw[ct]; end
                        else if (tw[ct] != pBw[cb]) conflict3 = 1'b1;
                    end
                end
            end
        end
        for (ct = 0; ct < 4; ct = ct + 1)
            selB[ct] = (tw[ct] != pAw[tb[ct]]);
    end

    (* ramstyle = "M10K, no_rw_check" *)
    reg  [TEXEL_WIDTH - 1 : 0]  bank0 [0 : WORDS - 1];
    (* ramstyle = "M10K, no_rw_check" *)
    reg  [TEXEL_WIDTH - 1 : 0]  bank1 [0 : WORDS - 1];
    reg  [TEXEL_WIDTH - 1 : 0]  q0A, q0B, q1A, q1B;
    // fill: beat k of the line holds texels k*TPB .. k*TPB+TPB-1; even texels go to bank 0, odd to bank 1
    wire [WA_W - 1 : 0]         fwA;
    generate
        if (WPB > 1) begin : g_fw2 assign fwA = { fillIdx, fBeat, 1'b0 }; end
        else         begin : g_fw1 assign fwA = { fillIdx, fBeat }; end
    endgenerate
    wire [WA_W - 1 : 0]         fwB = fwA + 1'b1;
    wire [WA_W - 1 : 0]         a0A = doFill ? fwA : pAw[0];
    wire [WA_W - 1 : 0]         a1A = doFill ? fwA : pAw[1];
    wire [WA_W - 1 : 0]         a0B = doFill ? fwB : pBw[0];
    wire [WA_W - 1 : 0]         a1B = doFill ? fwB : pBw[1];
    always @(posedge aclk)
    begin
        // port A
        if (doFill) bank0[a0A] <= rqHead[0 * TEXEL_WIDTH +: TEXEL_WIDTH];
        q0A <= bank0[a0A];
        if (doFill) bank1[a1A] <= rqHead[1 * TEXEL_WIDTH +: TEXEL_WIDTH];
        q1A <= bank1[a1A];
    end
    generate
        if (WPB > 1)
        begin : g_portb_fill
            // a 64-bit beat carries two even and two odd texels: port B writes the second pair
            always @(posedge aclk)
            begin
                if (doFill) bank0[a0B] <= rqHead[2 * TEXEL_WIDTH +: TEXEL_WIDTH];
                q0B <= bank0[a0B];
                if (doFill) bank1[a1B] <= rqHead[3 * TEXEL_WIDTH +: TEXEL_WIDTH];
                q1B <= bank1[a1B];
            end
        end
        else
        begin : g_portb_read
            always @(posedge aclk)
            begin
                q0B <= bank0[pBw[0]];
                q1B <= bank1[pBw[1]];
            end
        end
    endgenerate

    // output FIFO (4 quads), fed one clock after a read
    reg                     sB [0 : 3];
    reg                     sBank [0 : 3];
    reg  [ 3 : 0]           sUsed;
    reg  [4 * TEXEL_WIDTH + 4 - 1 : 0] oq [0 : 3];
    reg  [ 1 : 0]           oqWr, oqRd;
    wire [TEXEL_WIDTH - 1 : 0] rt [0 : 3];
    generate
        for (g = 0; g < 4; g = g + 1)
        begin : g_out
            assign rt[g] = !sUsed[g] ? { TEXEL_WIDTH { 1'b0 } }
                         : (sBank[g] ? (sB[g] ? q1B : q1A) : (sB[g] ? q0B : q0A));
        end
    endgenerate
    wire                    outPop = m_tr_valid && m_tr_ready;
    assign m_tr_valid = outCnt != 0;
    wire [4 * TEXEL_WIDTH + 4 - 1 : 0] oHead = oq[oqRd];
    assign m_tr_texel_00 = oHead[0 * TEXEL_WIDTH +: TEXEL_WIDTH];
    assign m_tr_texel_01 = oHead[1 * TEXEL_WIDTH +: TEXEL_WIDTH];
    assign m_tr_texel_10 = oHead[2 * TEXEL_WIDTH +: TEXEL_WIDTH];
    assign m_tr_texel_11 = oHead[3 * TEXEL_WIDTH +: TEXEL_WIDTH];
    assign m_tr_used     = oHead[4 * TEXEL_WIDTH +: 4];

    // statistics (simulation)
    integer st;
    reg [63 : 0] stQuads, stFills, stDedup, stConflict3, stFillWait, stOutWait;

    always @(posedge aclk)
    begin
        if (!resetn)
        begin
            cqRd <= 0; fBeat <= 0; rqWr <= 0; rqRd <= 0;
            outCnt <= 0; rdPend <= 0; oqWr <= 0; oqRd <= 0;
            stQuads <= 0; stFills <= 0; stDedup <= 0; stConflict3 <= 0; stFillWait <= 0; stOutWait <= 0;
        end
        else
        begin
            // R FIFO
            if (m_axi_rvalid && m_axi_rready)
            begin
                rq[rqWr[RQ_LG - 1 : 0]] <= m_axi_rdata;
                rqWr <= rqWr + 1;
            end
            if (doFill)
            begin
                rqRd <= rqRd + 1;
                fBeat <= (fBeat == LAST_BEAT) ? { BEAT_W { 1'b0 } } : fBeat + 1'b1;
            end
            // commands
            if (fillDone || doRead) cqRd <= cqRd + 1;
            // the read's data lands next clock
            rdPend <= doRead;
            if (doRead)
            begin
                for (st = 0; st < 4; st = st + 1) begin sB[st] <= selB[st]; sBank[st] <= tb[st]; end
                sUsed <= rUsed;
                stQuads <= stQuads + 1;
                if ((rUsed == 4'b1111) && !(pBv[0] && pBv[1])) stDedup <= stDedup + 1;
                if (conflict3) stConflict3 <= stConflict3 + 1;
            end
            if (fillDone) stFills <= stFills + 1;
            if (cmdFill && rqEmpty) stFillWait <= stFillWait + 1;
            if (cmdRead && !outSpace) stOutWait <= stOutWait + 1;
            if (rdPend)
            begin
                oq[oqWr] <= { sUsed, rt[3], rt[2], rt[1], rt[0] };
                oqWr <= oqWr + 1;
            end
            if (outPop) oqRd <= oqRd + 1;
            outCnt <= outCnt + (rdPend ? 3'd1 : 3'd0) - (outPop ? 3'd1 : 3'd0);
        end
    end

endmodule

// TexQuadCacheTagCopy: one copy of TexQuadCache's TAG_RAM 1 tags, a true-dual-port RAM, port A written (we) or read
// at aA, port B read at aB, both reads registered in the block.  A read made in a clock that writes is never used by
// TexQuadCache, hence no_rw_check.  rdEn is unused here.
// ramstyle: "M10K" (Cyclone V), as for TexQuadCache's bank0 / bank1.
module TexQuadCacheTagCopy #(
    parameter AW = 8,
    parameter DW = 14
) (
    input  wire                 clk,
    input  wire                 we,
    input  wire [AW - 1 : 0]    aA,
    input  wire [DW - 1 : 0]    d,
    input  wire [AW - 1 : 0]    aB,
    input  wire                 rdEn,
    output reg  [DW - 1 : 0]    qA,
    output reg  [DW - 1 : 0]    qB
);
    (* ramstyle = "M10K, no_rw_check" *)
    reg  [DW - 1 : 0]   mem [0 : (1 << AW) - 1];
    always @(posedge clk)
    begin
        if (we) mem[aA] <= d;
        qA <= mem[aA];
    end
    always @(posedge clk)
    begin
        qB <= mem[aB];
    end
endmodule
