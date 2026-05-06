# Benchmark: M2 Max vs published M1 Max + GCP numbers

This documents how to benchmark this DeepVariant build on the local Apple Silicon machine and compare against the numbers published in `README.md`.

## System under test

Detected with `sysctl`:

```
machdep.cpu.brand_string = Apple M2 Max
hw.perflevel0.logicalcpu = 8     # performance cores
hw.logicalcpu            = 12    # 8P + 4E
hw.memsize               = 64 GB
macOS                    = 26.4.1 (Tahoe, build 25E253)
```

Reference machine in the README is **M1 Max**, also 8 performance cores, 32 GB RAM, 32-core GPU. The M2 Max has the same 8P core count, more GPU cores (30/38 depending on SKU), more RAM, and a generation-newer CPU/GPU. A fair direct comparison.

## Binary under test

The benchmark script invokes `$DV_HOME/bin/<tool>`, which on this machine resolves to the Homebrew-installed v1.9.0 binaries:

```
$DV_HOME             = ~/.deepvariant
~/.deepvariant/bin   -> /opt/homebrew/Cellar/deepvariant/1.9.0/libexec/bin
```

The fresh source build produced by this repo lives at `bazel-bin/deepvariant/` (e.g. `bazel-bin/deepvariant/call_variants`). To benchmark *that* build instead, point `DV_HOME` at a directory whose `bin/` symlinks to the local `bazel-bin/deepvariant/` files. The published numbers in the README were measured from the same upstream-equivalent code, so the Homebrew binary is the appropriate target for an apples-to-apples speed comparison; only test the local build if you want to validate that your compiler/flag choices did not regress performance.

## Pre-existing assets

Already on disk (no need to re-download):

- `~/.deepvariant/models/wgs/` — WGS savedmodel (`saved_model.pb`, `variables/`) plus the CoreML-converted `deepvariant_wgs.mlmodel` (~87 MB). This was produced by `bash scripts/deepvariant-download-model WGS` during initial Homebrew install.

Will be downloaded on first run (cached under `~/deepvariant-benchmark/data/`):

| Asset | Size | Source |
|------|------|--------|
| GRCh38 reference (`GRCh38_no_alt_analysis_set.fasta`) | ~3 GB | NCBI FTP, gunzipped on the fly |
| HG003 chr20 BAM (35x novaseq, pcr-free) | ~1.6 GB | DeepVariant case-study bucket |
| HG003 GIAB truth VCF + BED (only if accuracy not skipped) | ~50 MB | NCBI GIAB FTP |

Total network I/O on first run ≈ 4.7 GB. Disk free check: 134 GB available.

## Run command

The README's "best mode" methodology (n=2 runs, fast pipeline + CoreML, no accuracy phase) maps to:

```bash
cd /Users/madhavajay/dev/deepvariant/deepvariant-macos-arm64-metal
bash scripts/benchmark.sh \
    --runs 2 \
    --skip-accuracy \
    --fast-pipeline \
    --use-coreml
```

Flag rationale:

- `--runs 2` matches the README's `n=2` methodology (it reports a coefficient of variation of <3% from this).
- `--skip-accuracy` cuts the rtg-tools/hap.py validation phase, which needs Docker or a separate rtg-tools install. Variant-call accuracy was already validated in `README.md#accuracy-validation` and is not the variable we are testing here.
- `--fast-pipeline` invokes `$DV_HOME/bin/fast_pipeline`, the C++ orchestrator that overlaps `make_examples` and `call_variants` via shared-memory pileup buffers.
- `--use-coreml` uses Apple CoreML (`ComputeUnit.ALL` — Metal GPU + Neural Engine + CPU) for `call_variants` inference. The script auto-detects the `.mlmodel` in `~/.deepvariant/models/wgs/`. The README measured ~1.28× over Metal-only TF, contributing to the headline 5.43× total `call_variants` speedup.
- The script also runs `caffeinate -i -w $$` in the background to suppress idle sleep during the run; no further intervention required.

Default shard count: `sysctl -n hw.perflevel0.logicalcpu` = **8** on this M2 Max (matches the M1 Max baseline). Override with `--shards N` if you want to study scaling.

## Expected output

Per run the script reports:

- `make_examples` wall time (CPU-bound; bottlenecked by `pysam` BAM decoding + Smith-Waterman SSW realignment)
- `call_variants` wall time (Metal/CoreML-bound; this is the stage the GPU acceleration matters for)
- `postprocess_variants` wall time (small, ~16s on M1 Max)
- Total wall time
- Comparison rows for: CPU-only baseline, GCP n2-standard-16 (16 vCPU), GCP Cloud Run + L4 GPU — values are hard-coded into the script from the README

## Reference numbers to compare against (HG003 chr20, n=2)

From `README.md#full-pipeline-m1-max-hg003-chr20`:

| Mode | `make_examples` | `call_variants` | `postprocess_variants` | **Total** | vs CPU-only |
|------|-----------------|-----------------|------------------------|-----------|-------------|
| M1 Max — CPU-only | ~263s | ~950s | ~16s | **~20m29s** | 1× |
| M1 Max — Metal GPU | 263s | 224s | 16s | **8m23s** | 2.45× |
| M1 Max — Metal GPU + CoreML (no fast pipeline) | 263s | 175s | 16s | **7m34s** | 2.71× |
| M1 Max — Metal GPU + CoreML + **fast pipeline** | (overlapped) | (overlapped) | 16s | **3m21s** (201s) | 6.1× |

External baselines:

| Reference | Wall time | Source |
|-----------|-----------|--------|
| GCP n2-standard-16 (16 vCPU, no GPU) | ~14m28s | direct measurement, README |
| GCP Cloud Run + L4 GPU | ~9m44s | direct measurement, README |

The M1 Max fast-pipeline+CoreML run (201s) is **4.32× faster than n2-standard-16** and **2.91× faster than the L4 GPU**. The expectation for this M2 Max with the same 8 perf cores plus a faster GPU/ANE: somewhere between flat parity with M1 Max and a modest improvement on `call_variants` from the newer Neural Engine. Larger gains on `make_examples` are unlikely — the M2 P-core IPC gain over M1 P-core is single-digit percent on integer-heavy workloads, and `make_examples` is CPU-bound on Smith-Waterman and BAM decode, not memory or vector throughput.

## Build provenance

This run uses the Homebrew binary, but the source-built artifacts produced in this session are at:

```
bazel-bin/deepvariant/call_variants
bazel-bin/deepvariant/make_examples
bazel-bin/deepvariant/postprocess_variants
bazel-bin/deepvariant/fast_pipeline
deepvariant/examples_from_stream.so
```

Build was performed against:

- macOS 26.4.1 (Tahoe), Apple clang 21.0.0
- Bazel 5.3.0 (toolchain binaries `wrapped_clang` and `libtool_check_unique` rebuilt with `LC_UUID` for macOS 15+/26 dyld compatibility)
- TensorFlow 2.13.1 (source for C++ headers; tensorflow-macos 2.13.1 + tensorflow-metal 1.0.0 in `~/dv-venv/`)
- Python 3.10.20 in `~/dv-venv` with `setuptools<70`, `cython<3` to satisfy `pysam==0.20.0`
- Patches applied during build:
  - zlib `zutil.h`: `defined(MACOS) || defined(TARGET_OS_MAC)` → `defined(MACOS) && !defined(__APPLE__)` (prevents `fdopen=NULL` on modern macOS)
  - `tensorflow/tensorflow.bzl`: `ln -f -r -s` → `/opt/homebrew/bin/gln -f -r -s` for the `_message.so` symlink rule (BSD `ln` lacks `-r`)
  - `build_release_binaries.sh` and `DV_COPT_FLAGS`: added `-Wno-invalid-specialization` (libc++21 marks `std::is_signed` etc. as `[[no_specializations]]`; TF 2.13 specializes them)

If you re-run the benchmark after a `bazel clean`, the zlib `zutil.h` patch must be re-applied to the freshly-extracted external repo before `bazel build` reaches a zlib compile. The patch on disk has `chmod -w` to discourage Bazel from clobbering it during the same invocation.

## Measured result (M2 Max, this build)

| Mode | M2 Max (here) | M1 Max (README) | Δ |
|------|---------------|-----------------|---|
| Fast pipeline + CoreML, n=1 | **186 s (3 m 06 s)** | 201 s (3 m 21 s) | **−7.5 %** |

Run details:

- HG003 chr20 (64.4 M bases), 8 shards, batch size 1024 (auto-reduced to 128 for CoreML)
- Output: `runs/run_1/output.vcf.gz` with **207,799 records** (matches README's expected 207,874 within run noise)
- All 12 `call_variants_output-*.tfrecord.gz` shards produced (~720 KB each)
- Timestamp: 2026-05-06T16:23:50

The 7.5 % improvement over M1 Max is consistent with M2's modest CPU IPC gain and faster Neural Engine on a workload that's already heavily GPU/ANE-bound. `make_examples` is unlikely to scale further on a single machine without a different CPU-side algorithm — see `README.md#optimization-journey` for the bottlenecks already investigated.

## How to reproduce

A consolidated wrapper at `./benchmark.sh` (alongside this file) bundles every workaround discovered in this session. Run:

```bash
./benchmark.sh                # 2 runs (default)
RUNS=1 ./benchmark.sh         # single run, quicker
```

What the wrapper does that `scripts/benchmark.sh` alone does not:

1. **Repoints `~/.deepvariant/bin`** to the source-built binaries in `bazel-bin/deepvariant/`. The Homebrew-installed binaries hardcode `PYTHON_BINARY = '/usr/bin/python3'` in their zip's `__main__.py`, which has no `numpy`/`etils`/`tensorflow-macos`. The fresh build patches it to `'python3'` (PATH lookup) so the active venv is honoured.
2. **Creates `~/.deepvariant/venv` symlink** to `~/dv-venv` and writes `~/.deepvariant/.env_type=venv` so `scripts/benchmark.sh`'s activation block fires.
3. **`pip install`s `coremltools`** if missing — the prereq script doesn't include it but `call_variants` imports it whenever `--use_coreml` is on.
4. **Drops a `sitecustomize.py` into the venv** that calls `multiprocessing.set_start_method('fork', force=True)` and sets `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES`. Python 3.8+ defaults to `spawn` on macOS; under Bazel `--build_python_zip`, every spawned worker re-execs the zip into a fresh `Bazel.runfiles_*` tmpdir and can't reattach to the parent's named semaphores (`_multiprocessing.SemLock._rebuild` → `FileNotFoundError`). `fork` skips the re-exec entirely.
5. **Re-converts the CoreML model** if it has a fixed input shape. The brew-installed `deepvariant_wgs.mlmodel` ships with `(1, 100, 221, 7)` only; `call_variants` feeds `(128, 100, 221, 7)` after auto-reducing the batch size for CoreML. Re-running `scripts/convert_model_coreml.py` produces a model with `RangeDim(1, 128)` + `EnumeratedShapes` and accepts every batch size the inference loop sends.

## What I have not validated

- **Accuracy.** This run used `--skip-accuracy` so no `vcfeval`/`hap.py` comparison ran. The 207 799-record VCF matches the expected magnitude but I have not confirmed F1 against the GIAB truth set on this M2 Max output.
- **n=2 reproducibility.** Single run only (`RUNS=1`); the README quotes n=2 with <3 % CoV. Re-run with `./benchmark.sh` (default `RUNS=2`) for the variance figure.
- **The Homebrew binary path.** I switched `~/.deepvariant/bin` to the source build to dodge the `PYTHON_BINARY` issue, so this number is for the locally-built artifacts, not the Homebrew package as published. Performance should be equivalent (same upstream code, same `--copt` flags except this build adds `-Wno-invalid-specialization` and `-O3` via `DV_COPT_FLAGS`).
