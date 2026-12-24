# Sparse GCN Accelerator

[![CI](https://github.com/inQuitiVe/sparse-gcn-accelerator/actions/workflows/ci.yml/badge.svg)](https://github.com/inQuitiVe/sparse-gcn-accelerator/actions/workflows/ci.yml)

**Why it is needed.** A graph convolutional network (GCN) learns from data such as social networks and molecules. Each layer computes `A · X · W`, where `A` says which nodes are connected, `X` holds the node features and `W` the weights. `A` and `X` are mostly zeros. In our test graphs 90% of `X` and 95% of `A` are zero, so a design that treats them as dense matrices spends most of its work multiplying by zero.

**What we built.** An accelerator in Verilog that receives only the non-zero features and needs no multiplier for `A`, because its entries are 0 or 1. For one layer of a 100-node graph:

| | Dense matrices | This design |
|---|---|---|
| Multiplications for `X · W` | 25,600 | **2,424** (91% fewer) |
| Multiplications for `A · XW` | 80,000 | **0** (additions only) |
| 16-bit words sent in the four passes of a layer | 13,060 | **2,684** (79% fewer) |

All 13,600 outputs of 17 test cases match a bit-accurate model. The time does not shrink in the same way: a layer takes about 39,000 cycles, only 5% fewer than with a dense `X`, because `A` is still read as a dense matrix. [Results](#results) shows what that costs.

## At a glance

| Property | Value |
|---|---|
| Graph | 100 nodes, 32 input features, 8 output features |
| Adjacency matrix `A` | Constant in the RTL (`rtl/adjacency.vh`, an example graph). A different graph needs a new synthesis |
| Number format | FP16 (IEEE 754 half precision) for inputs, outputs and arithmetic |
| Processing elements (PEs) | 2 multiply-and-add PEs for `X · W`, 2 add-only PEs for `A · XW` |
| Interface | 16-bit input and 16-bit output, one word per cycle |
| Cycles per layer | 37,508 to 39,916 on the eight random test cases |
| Synthesis | 37,585 generic cells, of which 8,355 are flip-flops, and no latches (Yosys 0.72). No process library, so no area or clock frequency |
| Verification | 17 system test cases, 200,000 cases per arithmetic unit, simulation of the synthesized netlist |

## Block diagram

```mermaid
flowchart TB
    IN["16-bit input: weights, then non-zero features"] --> S1
    subgraph ST1["Stage 1: X · W"]
        S1["Scheduler1<br/>weights of two columns"] --> P12["PE_1, PE_2<br/>FP16 multiply and add"]
    end
    P12 -->|"rows of XW that are not zero"| S2
    subgraph ST2["Stage 2: A · XW"]
        S2["Scheduler2<br/>row buffer, adjacency matrix, output buffer"] <--> P34["PE_3, PE_4<br/>FP16 add only"]
    end
    S2 --> OUT["16-bit output: two columns of A · X · W"]
```

## What we did

The project started as the final project of a chip design course in June 2022. The last version from the course did not compile, and stage 2 and the output were not finished. They were completed in December 2026.

| Stage | Work | Where |
|---|---|---|
| Architecture (2022) | Two stages that work at the same time, two output columns per pass | [docs/design.md](docs/design.md) |
| Design (2022) | Scheduler for the sparse input, FP16 multiplier and adder, PEs | `rtl/Scheduler1.v`, `rtl/PE.v` |
| Design (2026) | Stage 2 control and buffers, input and output control | `rtl/Scheduler2.v`, `rtl/Top.v` |
| Debug (2026) | One error in the FP16 multiplier, two in the adder and one in the expected answers, see below | `rtl/PE.v`, `model/gcn_model.py` |
| Verification (2026) | Bit-accurate Python model (rewritten from the 2022 one), self-checking testbenches, CI | `model/`, `tb/` |

**The errors the 2022 tests could not show.**

| Error | Effect | Why the tests missed it |
|---|---|---|
| Multiplier: products below 2<sup>-14</sup> always shifted by one bit | Up to 512 times too large, 24,380 of 200,000 random products | The Python model used the same formula |
| Adder: differences below 2<sup>-14</sup> shifted by one bit too many | Result twice too large, 638 of 200,000 random additions | The Python model used the same formula |
| Adder: reads a bit that does not exist when the exponents differ by 11 | Simulation and synthesized gates disagree, 1,961 of 200,000 | There was no gate-level simulation |
| Expected answers: the integer 1 in `A` read as an FP16 number | The bits `0…01` mean 2<sup>-24</sup> in FP16, so a correct design would fail | Stage 2 never produced an output to compare |

The arithmetic units are now also compared with exact arithmetic over the whole number range, and the synthesized netlist is simulated.

## Design exploration

Two questions about stage 2 were written down in the 2022 source. Both are about its speed: it needs 100 cycles for each row of `XW`.

| Question | Options | Choice |
|---|---|---|
| Stage 1 is faster than stage 2. Where do its results wait? | Buffer them, or stop the input | **Buffer.** The input port stays simple and never waits. It costs 100 rows of storage |
| Store `A` as a list of neighbors? | Yes: about 5 cycles per row. No: 100 cycles per row | **No.** The simple version was finished first. The results show that this is the next step to take |

## Architecture

One pass computes two columns of the output, and four passes make a layer.

1. **Load.** The host sends 64 weights, then row, column and value of each non-zero feature. It sends them again in every pass, so the design needs no memory for `X`.
2. **Stage 1.** Scheduler1 looks up the two weights that belong to a feature. PE_1 and PE_2 multiply and accumulate until the row changes.
3. **Stage 2.** Scheduler2 stores each finished row and adds it to every output row whose node is connected to it. Rows that are zero are not stored.
4. **Send.** The two column indices, then 100 values per column.

Stage 2 starts as soon as the first row is stored, while the host is still sending. The pin protocol and the timing are in [docs/design.md](docs/design.md).

## Verification

| What is tested | How | Result | Command |
|---|---|---|---|
| Whole design | 17 cases of 800 outputs, compared bit by bit with the model | 13,600 of 13,600 match | `make test` |
| FP16 multiplier and adder | 200,000 random operand pairs each, against the model and against exact arithmetic | All match the model. Largest error: 1.00 unit in the last place (multiplier), 1.72 units of the larger operand (adder) | `make fp16` |
| Synthesized netlist | Three cases on the gates from Yosys, without gate delays. The command and CI run the short one | 2,400 of 2,400 match | `make gates` |
| Coding errors | Verilator lint, Yosys check for latches | Clean, with the waivers in `lint.vlt` | `make lint`, `make synth` |

The 17 cases are eight random ones and nine that aim at the corners: no zeros, only zeros, one feature per row, every second row empty, five rows, only the first feature, only the last feature, a graph where all nodes are connected, and a directed graph whose nodes are connected to themselves.

**Not covered.** The graph and the features are random, not taken from a real dataset. Power, area and clock frequency are not measured.

**Limits of the design.** It computes one layer of a fixed size, without the activation function and without the normalization that many GCNs apply to `A`. The host has to deliver one word per cycle without a pause, and at least one feature per pass.

## Results

| Test case | Non-zero features | Words sent | Cycles per layer | Load | Stage 2 after loading | Send |
|---|---|---|---|---|---|---|
| Random (`typical_1`) | 303 (9.5%) | 2,684 | 39,132 | 7% | 91% | 2% |
| No zeros (`dense_1`) | 3,200 (100%) | 25,860 | 41,348 | 63% | 36% | 2% |
| Five rows (`few_rows_1`) | 48 (1.5%) | 644 | 3,148 | 20% | 54% | 26% |

- **Sparse input saves traffic, not time.** The random case is only 5% faster than the case without zeros. Stage 2 takes 100 cycles per non-zero row in both, and is busy 97% of the time in the random case.
- **Empty rows save time.** Five rows instead of 95 make a layer 12 times faster, because stage 2 skips the others.
- **The next step is a sparse `A`.** A node has 4.7 neighbors on average, so about 95 of the 100 cycles per row add nothing.
- **FP16 is accurate enough here.** On the three cases with typical values, the largest error against double precision is 0.16% of the largest output.

A chip with the same two-stage architecture was later taped out in TSMC 0.18 µm. Its RTL is not in this repository, and the figures in its [design report](https://inquitive.github.io/assets/docs/gcn-accelerator-report.pdf) do not describe this code.

## Run it

Needs Icarus Verilog and Python 3 without extra packages. `make lint` needs Verilator, `make synth` and `make gates` need Yosys.

```bash
make -j4 test            # 17 test cases, under a minute
make fp16                # arithmetic units alone
make gates               # short case on the synthesized netlist
make waves TEST=typical_1
```

```text
rtl/     Top.v, Scheduler1.v, Scheduler2.v, PE.v, adjacency.vh (example graph)
tb/      tb_gcn.v (whole design), tb_fp16.v (arithmetic units)
model/   gcn_model.py: test data and expected results
docs/    design.md: protocol, timing, arithmetic
```

## Credits

Final project of IC Design Lab at National Taiwan University, spring 2022, by a student team. The 2022 version is commit `d486208`.
