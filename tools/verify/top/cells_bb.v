// cells_bb.v: black-box declarations of the library cells the GPIHost RTL instantiates by hand, so that yosys can
// elaborate rtl/ without the PDK. Pin names as in the IHP SG13 CMOS5L standard-cell library.
(* blackbox *)
module sg13cmos5l_dlygate4sd3_1 (
    output X,
    input  A
);
endmodule

(* blackbox *)
module sg13cmos5l_lgcp_1 (
    output GCLK,
    input  CLK,
    input  GATE
);
endmodule
