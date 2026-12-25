# Design notes

## Pins

| Signal | Direction | Meaning |
|---|---|---|
| `clk`, `rst` | in | Clock, asynchronous reset (active low) |
| `i_req` | in | Starts a pass |
| `i_cmd` | in | Marks the last feature of a pass |
| `i_p15` to `i_p0` | in | Input word |
| `o_result` | out | 0 while the design reads input or sends output, 1 otherwise and during reset |
| `o_rdy` | out | 1 while the design sends output |
| `o_p15` to `o_p0` | out | Output word |

## One pass

A pass computes output columns `c` and `c+1`, with `c` = 0, 2, 4, 6. `c` has to be even.

| Words | Content |
|---|---|
| 1 | `c` |
| 32 | Weights of column `c`, feature 0 first |
| 32 | Weights of column `c+1` |
| 2 per non-zero feature | `{row[7:0], column[7:0]}`, then the FP16 value. The features of a row follow each other directly |

The host drives a word after the rising clock edge and moves to the next one when `o_result` is 0 at the falling edge, as `tb/tb_gcn.v` does. `c` has to be on the port in the cycle after `i_req`. The design has no input-valid signal, so the host cannot pause. `i_cmd` is 1 together with the last value.

A pass needs at least one feature. If `X` is all zero, the host sends one feature with the value 0.

The output is one word `{c+1, c}`, then 100 values of column `c` and 100 values of column `c+1`, one per cycle, while `o_rdy` is 1.

## Timing

| Phase | Cycles per pass |
|---|---|
| Load | 65 + 2 per non-zero feature |
| Stage 2 | 100 per row of `XW` that is not zero. The first rows are processed during loading |
| Send | 201 |

A row of `XW` leaves stage 1 when the first feature of the next row arrives, or after `i_cmd` for the last row. Scheduler1 holds `o_valid` for two cycles per row. The second cycle carries zeros, which Scheduler2 does not store.

## Stage 2

For row `k` of `XW` and output row `b`, one cycle computes

    out[b] = out[b] + (A[b][k] ? XW[k] : 0)

for both columns. The add-only PE is combinational, so the output buffer is read and written in the same cycle. That path (buffer, adder, buffer) is likely to limit the clock frequency. No timing analysis was done.

`A` is a constant in `rtl/adjacency.vh`. The testbench replaces the file for each test case.

## FP16 arithmetic

A result that is too large becomes the largest finite value (65,504) instead of infinity. Infinity and NaN are not supported as inputs. Subnormal numbers are supported.

| Unit | Rounding | Largest error in 200,000 random cases |
|---|---|---|
| `FP16_multi` | Extra bits are dropped | 1.00 unit in the last place of the result |
| `FP16_add` | The smaller operand is rounded before the addition, the sum again after a carry | 1.72 units in the last place of the larger operand |

Below 2^-14, one unit in the last place is 2^-24. `make fp16` measures the errors against exact arithmetic.

## Errors the first tests could not show

| Error | Effect | Why the tests missed it |
|---|---|---|
| Multiplier: products below 2<sup>-14</sup> always shifted by one bit | Up to 512 times too large, 24,380 of 200,000 random products | The Python model used the same formula |
| Adder: differences below 2<sup>-14</sup> shifted by one bit too many | Result twice too large, 638 of 200,000 random additions | The Python model used the same formula |
| Adder: reads a bit that does not exist when the exponents differ by 11 | Simulation and synthesized gates disagree, 1,961 of 200,000 | There was no gate-level simulation |
| Expected answers: the integer 1 in `A` read as an FP16 number | The bits `0…01` mean 2<sup>-24</sup> in FP16, so a correct design would fail | Stage 2 never produced an output to compare |

## Test cases

`model/gcn_model.py` writes the input words, the expected output and the adjacency matrix of a case. The expected output uses the same arithmetic and the same order of additions as the hardware, so the comparison is exact.

| Case | Features |
|---|---|
| `wide` | 9% non-zero, any finite FP16 value |
| `typical` | 9% non-zero, values from 0.01 to 1, weights with standard deviation 0.25 |
| `dense` | No zeros |
| `one_per_row` | One feature per row, so rows leave stage 1 back to back |
| `half_rows` | Every second row is empty |
| `few_rows` | Five rows with features |
| `only_first`, `only_last` | A single feature, at the first or the last position |
| `full_graph` | 9% non-zero, all nodes connected |
| `directed` | 9% non-zero, `A` is not symmetric and has ones on the diagonal |
| `all_zero` | A single feature with the value 0 |

Two nodes are connected with a probability of 1 in 21, except in `full_graph`.
