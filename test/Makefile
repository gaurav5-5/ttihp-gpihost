# Makefile
# See https://docs.cocotb.org/en/stable/quickstart.html for more info
#
# Two designs can be in this repository:
#   real         the GPIHost chip (E0, E1, E2, LUT fabric, host link), tested by test.py
#   placeholder  the Tiny Tapeout example design, tested by test_placeholder.py
# src/ and the source_files list of info.yaml are always what the gds job hardens. When rtl/source_files.txt exists,
# src/ holds the placeholder and rtl/ holds the real chip, which is then simulated at RTL only.
#   make                     RTL test of the real chip (the default, wherever it lives)
#   make DESIGN=placeholder  RTL test of the placeholder (only when src/ holds it)
#   GATES=yes make           gate-level test of the hardened netlist, with the test of the design that was hardened

# defaults
SIM ?= icarus
FST ?= -fst # Use more efficient FST format
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(PWD)/../src
INFO_SOURCES = $(shell sed -n '/^ *source_files:/,/^[^ ]/s/^ *- *"\([^"]*\)".*/\1/p' $(PWD)/../info.yaml)
# The single-port 256x32 SRAM macro the real chip instantiates (sram0 in its project.v)
SRAM_MODELS = RM_IHPSG13_1P_256x32_c2_bm_bist.v RM_IHPSG13_1P_core_behavioral_bm_bist.v

ifneq ($(wildcard $(PWD)/../rtl/source_files.txt),)
HARDENED  = placeholder
REAL_DIR  = $(PWD)/../rtl
REAL_SOURCES = $(shell cat $(PWD)/../rtl/source_files.txt)
else
HARDENED  = real
REAL_DIR  = $(SRC_DIR)
REAL_SOURCES = $(INFO_SOURCES)
endif

ifneq ($(GATES),yes)
DESIGN ?= real
else
DESIGN ?= $(HARDENED)
endif

ifneq ($(DESIGN),real)
ifneq ($(DESIGN),placeholder)
$(error DESIGN must be real or placeholder, not '$(DESIGN)')
endif
ifneq ($(HARDENED),placeholder)
$(error DESIGN=placeholder, but src/ holds the real chip (no rtl/source_files.txt))
endif
endif
ifeq ($(GATES),yes)
ifneq ($(DESIGN),$(HARDENED))
$(error GATES=yes with DESIGN=$(DESIGN), but the hardened design (src/, info.yaml) is the $(HARDENED))
endif
endif

ifeq ($(DESIGN),real)
COCOTB_TEST_MODULES = test,test_paths
else
COCOTB_TEST_MODULES = test_placeholder
endif

ifneq ($(GATES),yes)

# RTL simulation:
SIM_BUILD				= sim_build/rtl_$(DESIGN)
ifeq ($(DESIGN),real)
VERILOG_SOURCES += $(addprefix $(REAL_DIR)/,$(REAL_SOURCES))
# SIM drops the synthesis black box of the SRAM (sram_bb.v); FUNCTIONAL selects the PDK SRAM model's functional
# branch. models/ holds copies of the PDK's SRAM models (Apache-2.0, headers kept) and a model of the delay cell.
COMPILE_ARGS    += -DSIM
COMPILE_ARGS    += -DFUNCTIONAL
VERILOG_SOURCES += $(addprefix $(PWD)/models/,$(SRAM_MODELS))
VERILOG_SOURCES += $(PWD)/models/sg13cmos5l_dlygate4sd3_1.v
COMPILE_ARGS    += -I$(REAL_DIR)
else
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(INFO_SOURCES))
endif

else

# Gate level simulation:
SIM_BUILD				= sim_build/gl
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DFUNCTIONAL
COMPILE_ARGS    += -DSIM
# Cell models for the PDK in $(PDK) (ihp-sg13cmos5l or ihp-sg13g2), e.g. sg13cmos5l_stdcell.v
PDK ?= ihp-sg13cmos5l
PDK_CELL_PREFIX = $(patsubst ihp-%,%,$(PDK))
PDK_LIBS_REF = $(PDK_ROOT)/$(PDK)/libs.ref
VERILOG_SOURCES += $(PDK_LIBS_REF)/$(PDK_CELL_PREFIX)_io/verilog/$(PDK_CELL_PREFIX)_io.v
# Newer PDK versions ship the UDP (user-defined primitive) models in a separate file
VERILOG_SOURCES += $(wildcard $(PDK_LIBS_REF)/$(PDK_CELL_PREFIX)_stdcell/verilog/$(PDK_CELL_PREFIX)_udp.v)
VERILOG_SOURCES += $(PDK_LIBS_REF)/$(PDK_CELL_PREFIX)_stdcell/verilog/$(PDK_CELL_PREFIX)_stdcell.v
ifeq ($(DESIGN),real)
# The SRAM macro's behavioural model, from the PDK the gate-level job installs
VERILOG_SOURCES += $(addprefix $(PDK_LIBS_REF)/$(PDK_CELL_PREFIX)_sram/verilog/,$(SRAM_MODELS))
endif

# this gets copied in by the GDS action workflow
VERILOG_SOURCES += $(PWD)/gate_level_netlist.v

endif

# Allow sharing configuration between design and testbench via `include`:
COMPILE_ARGS 		+= -I$(SRC_DIR)

# Include the testbench sources:
VERILOG_SOURCES += $(PWD)/tb.v
TOPLEVEL = tb

# include cocotb's make rules to take care of the simulator setup
include $(shell cocotb-config --makefiles)/Makefile.sim
