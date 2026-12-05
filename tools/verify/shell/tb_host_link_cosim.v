// tb_host_link_cosim.v - replays a pin trace produced by host_model.py into host_link and checks the
// result from the pins and the memory port only.
//   +TRACE=<file>  lines "t frm din", t = negedge number at which the host pins change
//   +MEM=<file>    expected payload, one hex byte per line
//   +N=<int>       host bit period in clocks (divider)
//   +TLOAD=<int>   negedge number at which FRM falls for the block-load frame
// Checks: payload in memory, write count, response byte decoded from DOUT (black box, IRQ-aligned),
// IRQ count, and the load time in clocks from FRM fall to IRQ. Prints one RESULT line.
`timescale 1ns/1ps
module tb_host_link_cosim;
    reg clk = 0, rst_n = 0, pin_frm = 1, pin_din = 0;
    wire pin_dout, pin_irq, mem_we;
    wire [15:0] mem_addr;
    wire [7:0]  mem_wdata;
    host_link dut(.clk(clk), .rst_n(rst_n), .pin_frm(pin_frm), .pin_din(pin_din),
                  .pin_dout(pin_dout), .pin_irq(pin_irq),
                  .mem_we(mem_we), .mem_addr(mem_addr), .mem_wdata(mem_wdata));
    always #5 clk = ~clk;

    reg [31:0] ev_t [0:262143];
    reg        ev_f [0:262143];
    reg        ev_d [0:262143];
    reg [7:0]  expmem [0:65535];
    reg [7:0]  mem [0:65535];
    reg [8*256-1:0] tracef, memf;
    integer fd, ne, ptr, a, b, c, nn, tload, plen, errors, wr_count, irq_count, pcyc, ncyc, k, m;
    integer irq_cyc1, irq_cyc2, dec_ok, limit;
    reg dout_ring [0:4095];
    reg [7:0] resp_byte;
    integer mism, pc_load;

    always @(posedge clk) begin
        pcyc = pcyc + 1;
        dout_ring[pcyc % 4096] = pin_dout;          // pre-edge value: what the host sees this clock
        if (mem_we) begin mem[mem_addr] <= mem_wdata; wr_count = wr_count + 1; end
        if (pin_irq) begin
            irq_count = irq_count + 1;
            if (irq_count == 1) irq_cyc1 = pcyc;
            if (irq_count == 2) begin
                irq_cyc2 = pcyc;
                // decode the response of the second frame: slot k (k = 1..8) is read at edge (m-1) - (9-k)*N
                m = pcyc;
                resp_byte = 8'h00;
                for (k = 1; k <= 8; k = k + 1)
                    resp_byte[k-1] = dout_ring[((m - 1) - (9 - k) * nn) % 4096];
            end
        end
    end

    // replay: FRM events are applied at negedge number t, DIN events at negedge number t + skew
    // (+SKEW=<int> shifts the data pin of the block-load frame only, against FRM and the clock, to measure the sampling margin)
    integer skew, pf, pd;
    reg [31:0] fe_t [0:262143];  reg fe_v [0:262143];  integer nf;
    reg [31:0] de_t [0:262143];  reg de_v [0:262143];  integer nd;
    always @(negedge clk) if (rst_n) begin
        ncyc = ncyc + 1;
        if (ncyc == tload) pc_load = pcyc;
        while (pf < nf && fe_t[pf] == ncyc) begin pin_frm <= fe_v[pf]; pf = pf + 1; end
        while (pd < nd && de_t[pd] == ncyc) begin pin_din <= de_v[pd]; pd = pd + 1; end
    end

    initial begin
        errors = 0; wr_count = 0; irq_count = 0; pcyc = 0; ncyc = 0; ptr = 0; ne = 0; mism = 0;
        irq_cyc1 = -1; irq_cyc2 = -1;
        if (!$value$plusargs("TRACE=%s", tracef)) begin $display("[FAIL] +TRACE missing"); $finish; end
        if (!$value$plusargs("MEM=%s", memf))     begin $display("[FAIL] +MEM missing");   $finish; end
        if (!$value$plusargs("N=%d", nn))         begin $display("[FAIL] +N missing");     $finish; end
        if (!$value$plusargs("TLOAD=%d", tload))  begin $display("[FAIL] +TLOAD missing"); $finish; end
        fd = $fopen(tracef, "r");
        if (fd == 0) begin $display("[FAIL] cannot open trace"); $finish; end
        while ($fscanf(fd, "%d %d %d", a, b, c) == 3) begin
            ev_t[ne] = a; ev_f[ne] = b[0]; ev_d[ne] = c[0]; ne = ne + 1;
        end
        $fclose(fd);
        if (!$value$plusargs("SKEW=%d", skew)) skew = 0;
        nf = 0; nd = 0; pf = 0; pd = 0;
        for (k = 0; k < ne; k = k + 1) begin
            if (k == 0 || ev_f[k] !== ev_f[k-1]) begin fe_t[nf] = ev_t[k]; fe_v[nf] = ev_f[k]; nf = nf + 1; end
            if (k > 0 && ev_d[k] !== ev_d[k-1]) begin de_t[nd] = ev_t[k] + ((ev_t[k] >= tload) ? skew : 0); de_v[nd] = ev_d[k]; nd = nd + 1; end
        end
        for (k = 0; k < 65536; k = k + 1) begin expmem[k] = 8'hxx; mem[k] = 8'h00; end
        $readmemh(memf, expmem);
        plen = 0;
        while (plen < 65536 && expmem[plen] !== 8'hxx) plen = plen + 1;
        rst_n = 0; repeat (8) @(posedge clk); rst_n = 1;
        limit = 400 + ev_t[ne-1] + 40 * nn + 200;
        while (irq_count < 2 && ncyc < limit) @(posedge clk);
        repeat (4) @(posedge clk);
        if (irq_count != 2) begin $display("[FAIL] irq_count = %0d, expected 2", irq_count); errors = errors + 1; end
        if (wr_count != plen) begin $display("[FAIL] wr_count %0d != payload %0d", wr_count, plen); errors = errors + 1; end
        for (k = 0; k < plen; k = k + 1) if (mem[k] !== expmem[k]) mism = mism + 1;
        if (mism != 0) begin $display("[FAIL] %0d payload bytes differ", mism); errors = errors + 1; end
        if (resp_byte !== 8'hA5) begin $display("[FAIL] response decoded from DOUT = %h, expected A5", resp_byte); errors = errors + 1; end
        $display("INFO N=%0d payload=%0d bytes: FRM fall to the IRQ edge = %0d clocks; response byte %h; %0d bytes written",
                 nn, plen, (irq_cyc2 - 1) - pc_load, resp_byte, wr_count);
        $display("LOADCLOCKS %0d", (irq_cyc2 - 1) - pc_load);
        if (errors == 0) $display("RESULT: PASS (0 errors)");
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
