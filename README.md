# Benchmarking various FFT implementations
FFTW3 run in FFTW_MEASURE mode. FFTW_PATIENT is death, and I wanted to give it a fair shot with the default. All benchmarks are compiled with per-machine instructions enabled: `-march={znver2,icelake-server,znver4} -O3`.

| MKL      | FFTW   | KISS             | Pocket   | DUCC              | Sleef         | Admiral |
|----------|--------|------------------|----------|-------------------|---------------|---------|
| 2026.0.0 | 3.3.11 | v131-101-ge5e3fac| 81d171a6 | 0.42.0-252-g40f0173| 3.9.0-41-g7623d6c | b8271ef |

FFTW3, MKL and gcc come from the cluster's Lmod modules (`modules/2.5-20261027 gcc/14.3.0 fftw/3.3.11 intel-oneapi-mkl/2026.0.0`); the module's FFTW3 carries the
OpenMP threading library, which `fftw3_omp_bench` links. Machines: Intel Xeon Platinum 8362 (icelake), AMD EPYC 7742 (rome), AMD EPYC 9474F (genoa).

Every arm makes one untimed call between plan construction and the timed loop. Since
admiral 7e62210 the plan builds on its first call, and ducc fills its plan cache there.
Without that call, a cell that runs one iteration times the first call: on genoa, 1-D 2^23
f64 admiral read 67 ns/pt without it and 8.3 ns/pt with it.

## Single threaded results
### 1D
![](fi/1d_c2c_st_icelake.png)
![](fi/1d_c2c_st_rome.png)
![](fi/1d_c2c_st_genoa.png)

### 2D
![](fi/2d_c2c_st_icelake.png)
![](fi/2d_c2c_st_rome.png)
![](fi/2d_c2c_st_genoa.png)

### 3D
![](fi/3d_c2c_st_icelake.png)
![](fi/3d_c2c_st_rome.png)
![](fi/3d_c2c_st_genoa.png)


## Multi threaded results
Benchmarks run on a whole node, using all cores (both sockets): rome 128 threads,
icelake 64, genoa 96 (SMT off):

```
export OMP_NUM_THREADS=<cores per node>

taskset -c 0-$((OMP_NUM_THREADS-1)) blah_bench args
```

mkl, fftw3, ducc and sleef take the thread count from `OMP_NUM_THREADS`, so they are
handed the node's full count at every size and decide internally what to do with it.
Admiral takes its count as a plan option and is passed `nthreads=0`, its auto setting:
serial below 32768 elements; past that a fitted wake-cost law picks the pool size —
up to every allowed physical core at the ceiling, equal to the `taskset` count. The
difference from the libraries is that admiral prices the wake cost against the work
per pass and drops to fewer threads, or to serial, on its own where a thread pool
costs more than it saves.

The OpenMP arms run with the runtime defaults: no `OMP_PROC_BIND`, no `OMP_PLACES`, no
`OMP_WAIT_POLICY` (ducc keeps `OMP_WAIT_POLICY=passive`, which its own pool ignores).

Known issue (fixed 2026-12-11): **OpenMP binding stopped the OpenMP arms from scaling.**
Every sweep before 2026-12-11 set `OMP_PROC_BIND=spread OMP_PLACES=threads`. On rome at 128
threads, 1-D 2^20 f64 then read 21715 us (mkl), 24888 us (fftw3) and 34777 us (sleef) per
call, against 2593, 3387 and 3951 us without the binding; serial mkl reads 1.4e4 us. mkl 3-D
16^3 read 2.6e5 us bound against 46 us unbound. On icelake, mkl scaled under both, while
fftw3 and sleef scale only without the binding: the geomean over all cells of serial time
over threaded time is 0.065 and 0.52 in the 2026-09-16 sweep, 0.93 and 1.80 in the
2026-12-11 sweep.
Under the binding, the MKL threading layer (GNU or Intel) makes no difference.
`OMP_WAIT_POLICY=passive` helps sleef and makes fftw3 3x to 7x slower at small sizes, so the
sweep sets neither. Without the binding, small cells show stalls of 25 to 60 ms per call
that move from cell to cell between runs. The cause of both effects is not established.

Known issue: **FFTW3 multi-threaded is too slow to plan on genoa.** With the binding,
`FFTW_MEASURE` planning at 96 threads ran for more than two hours without finishing one
transform size. Without the binding it finished 16 of 71 cells (1-D 2^8 to 2^23) before the 45 min limit of
the arm stopped it in 1-D 2^24 (Slurm job 7666180); rome finishes all 71 in 19 min.
`fftw3_omp` is therefore omitted from the genoa runs.

Known issue (fixed 2026-09-16): **MKL's FFTW3-compatibility wrapper is broken when
threaded.** Measured through `fftw_plan_with_nthreads` + `fftw_execute`, every mkl cell
past a point-count gate (1-D: 8192; both precisions, all three machines, several sweeps)
paid a per-CALL overhead of ms-to-~100 ms scale: 144 ms/call at 1-D f64 8192 on icelake
where the same transform through MKL's native DFTI reads 17.6 µs at 32 threads; 2-D 64²
f64 mkl-omp: 64.5 ms vs native 4.7 µs. It is a wrapper defect, not MKL's FFT (native
`DftiComputeForward` is healthy at every probed size/thread count), and not an
OpenMP-runtime interaction (reproduces under iomp5 and gomp, under ACTIVE spin and
immediate sleep). Sweeps before 2026-09-16 drew mkl-omp curves from that artifact and
no mkl-omp series predating this fix is usable. The mkl_omp arm now drives DFTI
natively; per MKL 2026.0, a threaded dim-1 descriptor must take the scalar length form
(the array-length form of `DftiCreateDescriptor` at dim 1 segfaults `commit`).

Known issue (found and fixed 2026-09-16, after the sweep below): **`DFTI_NUMBER_OF_USER_THREADS`
leaves MKL serial on AMD.** That parameter declares how many user threads share one descriptor;
`DFTI_THREAD_LIMIT` is the internal thread count. With the declaration in place, rome and genoa
measured the single-threaded time at every 1-D and 2-D size (ST/MT ratio 1.00 at 18 of 18 1-D
sizes on both) while icelake threaded normally, from one build and one batch shape. Probed per
knob against a per-cell serial reference (`fi/probe/mkl_thread_probe.cpp`, 1-D 2^20):
rome 0.99x with the declaration against 6.03x without it, genoa 0.98x against 22.99x, icelake
25.02x either way; unchanged under `MKL_THREADING_LAYER=GNU` and `=INTEL`. The arm now sets
`DFTI_THREAD_LIMIT`. Every mkl-omp number for rome and genoa in the 2026-09-16 sweep is
therefore invalid.

The charts come from the 2026-12-24 sweep, one node per machine (Slurm jobs: rome 7778919,
genoa 7778926, icelake 7778922), with admiral b8271ef. Each job runs the serial admiral arm
twice, back to back: the second run over the first reads 0.998 (rome), 0.996 (genoa) and 0.997
(icelake), geomean over 71 cells.

After the sweep, each job ran the admiral a5efb34 binaries of the 2026-12-13 sweep against the
b8271ef binaries on the same node, four runs each in the order old, new, new, old, old, new,
new, old. Time of b8271ef over a5efb34 (medians of the four runs), geomean over 71 cells, with
the smallest and the largest cell:

| machine | serial | threaded |
|---|---|---|
| icelake | 0.984 (0.76 to 1.12) | 0.973 (0.48 to 1.10) |
| rome | 0.963 (0.51 to 1.15) | 0.948 (0.55 to 1.34) |
| genoa | 0.982 (0.72 to 1.29) | 0.956 (0.56 to 1.29) |

A single cell can move with no change of the library. The kernel puts the arrays of the benchmark
on 4 KiB or on 2 MiB pages, which depends on the history of the heap. The 1.29 of genoa is such
a cell: 64^3 f32 takes 390 us on 4 KiB pages and 540 us on 2 MiB pages with both versions. On
rome, the order in which the linker puts the functions moves serial 64^2 f32 from 6.8 to 9.6 us.
A threaded run of either version can take 1.5 to 3 times the least time of its cell. On rome the
threaded cells from 2^22 to 2^25 depend on the NUMA node of the arrays. One thread touches them
first, so all pages are on one node. With `numactl --interleave=all` 2^22 f64 takes 5.9 ms, not
11.4 ms.

The serial 2^19 f64 cell of rome has a second cause. admiral times two routes in each process and
keeps the faster one, and `b8271ef` did not make a stable choice there: two of the four A/B runs
took 6.0 ms, the other two and the charts 4.7 ms. admiral `098f1b8` removes the cause.

Threaded arms vary more from run to run than serial arms. From the 2026-12-13 sweep to this one,
on other nodes with the same library versions, the geomean of each serial arm other than admiral
moved by 0.94x to 1.02x and that of each threaded arm by 0.87x to 1.34x. One cell of threaded
fftw3 on rome moved by 605x, and one of threaded sleef by 214x.

Speedup of each threaded arm over its serial arm in this sweep, geomean over the cells the
library runs. Without the binding, threaded mkl, fftw3 and sleef are still slower than serial
on rome, and threaded sleef on genoa:

| machine | mkl | fftw3 | sleef | ducc | admiral |
|---|---|---|---|---|---|
| icelake | 3.84 | 1.22 | 1.90 | 1.46 | 3.66 |
| rome | 0.92 | 0.12 | 0.44 | 1.15 | 2.23 |
| genoa | 2.18 | not run | 0.81 | 1.39 | 3.49 |

Note that KISS has openmp enabled, but I didn't do a separate build for it. Given its
performance, I am happy to ignore it. Pocket is single-threaded only. So the
multi-threaded plots carry mkl, fftw3, ducc, sleef and admiral.

### 1D
![](fi/1d_c2c_mt_icelake.png)
![](fi/1d_c2c_mt_rome.png)
![](fi/1d_c2c_mt_genoa.png)

### 2D
![](fi/2d_c2c_mt_icelake.png)
![](fi/2d_c2c_mt_rome.png)
![](fi/2d_c2c_mt_genoa.png)

### 3D
![](fi/3d_c2c_mt_icelake.png)
![](fi/3d_c2c_mt_rome.png)
![](fi/3d_c2c_mt_genoa.png)
