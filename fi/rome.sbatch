#!/bin/bash -e
#SBATCH --partition=gen
#SBATCH --nodes=1
#SBATCH --exclusive
#SBATCH --cpus-per-task=128   # every logical CPU of the node (SMT off on rocky9 rome; 256 if SMT ever returns)
#SBATCH --job-name=fft-bench
#SBATCH --output=rome.log
#SBATCH --constraint=rome&rocky9
#SBATCH --time=02:30:00   # rehearsal 00:51:06 at 416 cells (7039551); the 71/56-cell grid (006c03e) nearly doubles cells to 787 -> est 96.6 min; 1.55x headroom, re-derive after the first grid-carrying sweep

module purge
module load modules/2.5-20261027 gcc/14.3.0 fftw/3.3.11 intel-oneapi-mkl/2026.0.0
module list
lscpu | grep 'Model name'

# Build tree, made on a rocky9 host with the modules loaded above:
#   cmake -S $SLURM_SUBMIT_DIR/.. -B $SLURM_SUBMIT_DIR/../build-rome -G Ninja \
#         -DCMAKE_BUILD_TYPE=Release -DBENCH_ARCH=znver2
#   cmake --build $SLURM_SUBMIT_DIR/../build-rome
FFT_BENCH_PATH=$SLURM_SUBMIT_DIR/../build-rome

export OMP_NUM_THREADS=128
# No OpenMP binding: OMP_PROC_BIND=spread OMP_PLACES=threads stops the libgomp arms from scaling (README).
taskset -c 0-127 $FFT_BENCH_PATH/mkl_omp_bench --benchmark_out=mkl-omp-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0-127 $FFT_BENCH_PATH/fftw3_omp_bench --benchmark_out=fftw3-omp-rome.json --benchmark_out_format=json --benchmark_time_unit=us
OMP_WAIT_POLICY=passive taskset -c 0-127 $FFT_BENCH_PATH/ducc_omp_bench --benchmark_out=ducc-omp-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0-127 $FFT_BENCH_PATH/sleef_bench --benchmark_out=sleef-omp-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0-127 $FFT_BENCH_PATH/admiral_omp_bench --benchmark_out=admiral-omp-rome.json --benchmark_out_format=json --benchmark_time_unit=us

export OMP_NUM_THREADS=1
taskset -c 0 $FFT_BENCH_PATH/mkl_bench --benchmark_out=mkl-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0 $FFT_BENCH_PATH/fftw3_bench --benchmark_out=fftw3-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0 $FFT_BENCH_PATH/pocket_bench --benchmark_out=pocket-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0 $FFT_BENCH_PATH/kiss_bench --benchmark_out=kiss-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0 $FFT_BENCH_PATH/ducc_bench --benchmark_out=ducc-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0 $FFT_BENCH_PATH/sleef_bench --benchmark_out=sleef-rome.json --benchmark_out_format=json --benchmark_time_unit=us
taskset -c 0 $FFT_BENCH_PATH/admiral_bench --benchmark_out=admiral-rome.json --benchmark_out_format=json --benchmark_time_unit=us
# Same-binary control arm (fi/nd pattern: the after2 arm of fi/nd/nd_measure.sh, whose
# nd_reduce.py --ctl column prints the same-binary floor per cell). admiral2 is THE SAME
# binary re-run back-to-back so the two passes sit adjacent in time; geomean_table.py
# prints the admiral2/admiral floor. The sweep's unit of measurement is the whole-run,
# so interleaving happens at run granularity: per-cell interleave would need one process
# per cell and would no longer be the measurement the standings series is continuous with.
taskset -c 0 $FFT_BENCH_PATH/admiral_bench --benchmark_out=admiral2-rome.json --benchmark_out_format=json --benchmark_time_unit=us
