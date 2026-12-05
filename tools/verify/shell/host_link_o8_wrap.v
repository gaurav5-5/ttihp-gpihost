// host_link_o8_wrap.v - TEST ADAPTER ONLY. Lets the base host-link testbenches (tb_host_link.v, tb_host_link_cosim.v,
// written for the first host-link module) run unchanged against gp_host_link.
// It has that module's name and ports, ties the new inputs of gp_host_link to 0 (no bridged register data,
// no read data, no attention), and exposes the two internal names that the white-box base testbench reads
// (dut.state, dut.resp) by hierarchical reference. Nothing here is synthesised.
`timescale 1ns/1ps
module host_link (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        pin_frm,
    input  wire        pin_din,
    output wire        pin_dout,
    output wire        pin_irq,
    output wire        mem_we,
    output wire [15:0] mem_addr,
    output wire [7:0]  mem_wdata
);
    wire       mem_re_unused;
    wire       reg_we_unused;
    wire [7:0] reg_addr_unused;

    gp_host_link u (
        .clk(clk), .rst_n(rst_n), .pin_frm(pin_frm), .pin_din(pin_din),
        .pin_dout(pin_dout), .pin_irq(pin_irq),
        .mem_we(mem_we), .mem_re(mem_re_unused), .mem_addr(mem_addr), .mem_wdata(mem_wdata), .mem_rdata(8'h00),
        .reg_we(reg_we_unused), .reg_addr(reg_addr_unused), .reg_rdata(8'h00),
        .irq_att(1'b0)
    );

    // names read by tb_host_link.v (white-box): FSM state (6 = response) and the response byte register
    wire [2:0] state = u.state;
    wire [7:0] resp  = u.resp;
endmodule
