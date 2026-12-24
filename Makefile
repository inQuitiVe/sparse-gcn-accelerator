# Sparse GCN accelerator
#
#   make test            all test cases (800 outputs each) against the bit-accurate model
#   make test TESTS="wide_1 dense_1"
#   make fp16            the FP16 multiplier and adder alone, 200,000 cases each
#   make lint            Verilator lint
#   make synth           Yosys synthesis to generic gates; fails on a latch
#   make gates           a short test case on the synthesized netlist
#   make waves TEST=typical_1
#
# Needs Icarus Verilog and Python 3; lint needs Verilator, synth and gates need Yosys.
# All output goes to build/.

B      := build
RTL    := $(addprefix rtl/,Top.v Scheduler1.v Scheduler2.v PE.v)
MODEL  := model/gcn_model.py
PYTHON ?= python3
IV     := iverilog -g2005

# <case>_<seed>; model/gcn_model.py describes the cases
TESTS  ?= $(foreach s,1 2 3 4 5,wide_$(s)) $(foreach s,1 2 3,typical_$(s)) \
          dense_1 one_per_row_1 half_rows_1 few_rows_1 only_first_1 only_last_1 full_graph_1 directed_1 all_zero_1
TEST   ?= typical_1
GATES  ?= few_rows_1

seed    = $(lastword $(subst _, ,$(1)))
case    = $(patsubst %_$(call seed,$(1)),%,$(1))
nwords  = $$(wc -l < $(B)/$(1)/input.mem | tr -d ' ')

.PHONY: test fp16 lint synth gates waves
.SECONDARY:
.DELETE_ON_ERROR:

test: $(TESTS:%=$(B)/%/log.txt)
	@for t in $(TESTS); do printf '%-14s ' $$t; tail -1 $(B)/$$t/log.txt; done
	@echo "$(words $(TESTS)) of $(words $(TESTS)) test cases pass"

$(B)/%/input.mem: $(MODEL)
	@$(PYTHON) $(MODEL) data --case $(call case,$*) --seed $(call seed,$*) --out $(B)/$*

$(B)/%/log.txt: $(B)/%/input.mem $(RTL) tb/tb_gcn.v
	@$(IV) -I$(B)/$* -Ptb_gcn.WORDS=$(call nwords,$*) -o $(B)/$*/sim.vvp tb/tb_gcn.v $(RTL)
	@cd $(B)/$* && vvp -n sim.vvp > log.txt
	@tail -1 $@ | grep -q '^PASS' || { echo "$*:"; cat $@; exit 1; }

fp16:
	@$(PYTHON) $(MODEL) fp --out $(B)/fp16
	@$(IV) -o $(B)/fp16/sim.vvp tb/tb_fp16.v rtl/PE.v
	@cd $(B)/fp16 && vvp -n sim.vvp > /dev/null
	@$(PYTHON) $(MODEL) fpcheck --out $(B)/fp16

# Verilator 5.020 (Ubuntu 24.04) unrolls loops up to 64 steps by default; the buffers have 100.
lint:
	verilator --lint-only -Wall --unroll-count 128 -Wno-DECLFILENAME -Wno-WIDTHEXPAND -Irtl --top-module GCN lint.vlt $(RTL)

synth: | $(B)
	yosys -q -l $(B)/synth.log -p "read_verilog -Irtl $(RTL); hierarchy -check -top GCN; proc; \
	    select -assert-none t:\$$dlatch t:\$$adlatch; synth -flatten -top GCN; check -assert; \
	    tee -o $(B)/synth_stat.txt stat"
	@cat $(B)/synth_stat.txt

# The netlist is made per test case because the adjacency matrix is part of the design.
# Yosys looks for adjacency.vh beside the source first, so the sources are copied to it.
gates: $(GATES:%=$(B)/%/gates.txt)
	@for t in $(GATES); do printf '%-14s ' $$t; tail -1 $(B)/$$t/gates.txt; done

$(B)/%/gates.txt: $(B)/%/input.mem $(RTL) tb/tb_gcn.v
	@cp $(RTL) $(B)/$*/
	yosys -q -p "read_verilog $(addprefix $(B)/$*/,$(notdir $(RTL))); synth -flatten -top GCN; \
	    write_verilog -noattr $(B)/$*/netlist.v"
	$(IV) -Ptb_gcn.WORDS=$(call nwords,$*) -o $(B)/$*/gates.vvp tb/tb_gcn.v $(B)/$*/netlist.v
	cd $(B)/$* && vvp -n gates.vvp > gates.txt
	@tail -1 $@ | grep -q '^PASS' || { echo "$*:"; cat $@; exit 1; }

waves: $(B)/$(TEST)/input.mem
	$(IV) -DDUMP_VCD -I$(B)/$(TEST) -Ptb_gcn.WORDS=$(call nwords,$(TEST)) -o $(B)/$(TEST)/waves.vvp tb/tb_gcn.v $(RTL)
	cd $(B)/$(TEST) && vvp -n waves.vvp
	@echo "open $(B)/$(TEST)/waves.vcd"

$(B):
	mkdir -p $@
