// ciaa_kbdq.v -- keyboard queue: one key code at a time into the CIA-A serial port, as a real keyboard sends them.
// Copyright (c) 2026 Ruben Aparicio (@raparici)
// The next code waits for the guest's handshake (spmode low, high, low) or 143 ms; an unread code is kept for 8 timeouts.

module ciaa_kbdq #(
	parameter [19:0] GAP_CLK7 = 20'd3405,      // 480 us in 7.09 MHz ticks
	parameter [19:0] TMO_CLK7 = 20'd1014412,   // 143 ms
	parameter  [3:0] CAP_TMO  = 4'd8           // timeouts in a row without a read before an unread code is given up
)(
	input            clk,
	input            clk7_en,
	input            reset,
	input            in_strobe,     // a key code from the framework (one clk7 tick)
	input      [7:0] in_data,
	input            spmode,        // CRA bit 6: serial port output = the guest's handshake
	input            sdr_rd,        // the guest reads SDR
	output reg       out_strobe,    // load SDR and raise the interrupt (one clk7 tick)
	output reg [7:0] out_data
);

reg  [7:0] mem [0:63];
reg  [6:0] wp, rp;
reg        busy;                           // the head is in SDR, not yet released
reg [19:0] cnt;                            // ticks since the last load (busy) or release (idle)
reg        hs_lo, hs_hi;                   // handshake: spmode seen low, then high, since the load
reg        seen;                           // the guest has read this code
reg  [3:0] nrd_tmo;                        // timeouts in a row without a read

initial begin
	out_strobe = 1'b0; out_data = 8'd0;
	wp = 7'd0; rp = 7'd0; busy = 1'b0; cnt = TMO_CLK7; hs_lo = 1'b0; hs_hi = 1'b0; seen = 1'b0; nrd_tmo = 4'd0;
end

wire [6:0] level = wp - rp;
wire empty = (wp == rp);
wire full  = (level == 7'd64);
wire rd_new = sdr_rd & ~out_strobe;             // SDR loads at the end of the out_strobe tick: a read in it is the old code's
wire got    = seen | rd_new;
wire hold   = ~got & (nrd_tmo < CAP_TMO - 4'd1);

always @(posedge clk) begin
	if (clk7_en) begin
		out_strobe <= 1'b0;
		if (cnt != TMO_CLK7) cnt <= cnt + 20'd1;

		if (in_strobe & ~reset & ~full) begin
			mem[wp[5:0]] <= in_data;
			wp <= wp + 7'd1;
		end

		if (sdr_rd) nrd_tmo <= 4'd0;

		if (reset) begin
			wp <= 7'd0; rp <= 7'd0; busy <= 1'b0; cnt <= TMO_CLK7;
			hs_lo <= 1'b0; hs_hi <= 1'b0; seen <= 1'b0; nrd_tmo <= 4'd0;
		end else if (busy) begin
			if (~spmode) hs_lo <= 1'b1;
			if (spmode & hs_lo) hs_hi <= 1'b1;
			if (rd_new) seen <= 1'b1;
			if (hs_hi & ~spmode) begin                   // the handshake has ended
				busy <= 1'b0; rp <= rp + 7'd1; cnt <= 20'd0;
			end else if (cnt == TMO_CLK7 - 20'd1) begin  // 143 ms without it
				cnt <= 20'd0;
				if (hold) nrd_tmo <= nrd_tmo + 4'd1;
				else begin
					busy <= 1'b0; rp <= rp + 7'd1;
					if (~got & (nrd_tmo != CAP_TMO)) nrd_tmo <= nrd_tmo + 4'd1;
				end
			end
		end else if (~empty && cnt >= GAP_CLK7 - 20'd1) begin
			out_data   <= mem[rp[5:0]];
			out_strobe <= 1'b1;
			busy  <= 1'b1; cnt <= 20'd0;
			hs_lo <= 1'b0; hs_hi <= 1'b0; seen <= 1'b0;
		end
	end
end

endmodule
