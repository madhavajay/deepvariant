#!/bin/bash
# Best-effort wrapper to benchmark DeepVariant on Apple Silicon (macOS ARM64)
# using the source build produced by build_release_binaries.sh and the
# Python venv at ~/dv-venv.
#
# This consolidates the workarounds discovered while debugging:
#   - Use the fresh bazel-bin/ build (PYTHON_BINARY = 'python3', not '/usr/bin/python3')
#   - Activate ~/dv-venv via $DV_HOME/.env_type marker
#   - Install coremltools if missing (prereq script doesn't pin it)
#   - Force Python multiprocessing to use 'fork' instead of 'spawn' so make_examples'
#     internal Pool workers can reattach to the parent's semaphores (Bazel zip +
#     spawn re-execs into a fresh runfiles dir and breaks SemLock._rebuild)
#   - Use the pre-downloaded reference + BAM under ~/deepvariant-benchmark/data/

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
VENV="${HOME}/dv-venv"
DV_HOME="${HOME}/.deepvariant"
BENCH_DIR="${HOME}/deepvariant-benchmark"
DATA_DIR="${BENCH_DIR}/data"
RUNS=${RUNS:-2}

info()  { printf '\033[0;34m==>\033[0m %s\n' "$*"; }
fail()  { printf '\033[0;31mFAIL:\033[0m %s\n' "$*" >&2; exit 1; }

# ── 1. Sanity ────────────────────────────────────────────────────────────────
[[ -d "$VENV"           ]] || fail "venv not found at $VENV — run build-prereq-macos.sh first"
[[ -x "$REPO_DIR/bazel-bin/deepvariant/call_variants" ]] || fail "fresh build missing — run build_release_binaries.sh first"
[[ -d "$DV_HOME/models/wgs" ]] || fail "WGS model missing — run: bash scripts/deepvariant-download-model WGS"

# ── 2. Activate venv & install coremltools if absent ────────────────────────
# shellcheck disable=SC1091
source "$VENV/bin/activate"
if ! python -c "import coremltools" 2>/dev/null; then
  info "Installing coremltools into $VENV (missing from prereq script)"
  pip install -q coremltools
fi

# ── 3. Point ~/.deepvariant at the fresh build + dv-venv ─────────────────────
# The brew install at /opt/homebrew/Cellar/deepvariant/1.9.0/libexec/bin/* hardcodes
# `PYTHON_BINARY = '/usr/bin/python3'` in each zip's __main__.py — those binaries
# can't pick up our venv at runtime. The fresh build patches it to 'python3'
# (PATH lookup), which honours the active venv.
info "Repointing $DV_HOME/bin -> fresh source build at $REPO_DIR/bazel-bin/deepvariant"
mkdir -p "$DV_HOME/bin"
for bin in call_variants make_examples postprocess_variants fast_pipeline \
           vcf_stats_report show_examples runtime_by_region_vis \
           convert_to_saved_model multisample_make_examples \
           load_gbz_into_shared_memory make_examples_pangenome_aware_dv \
           make_examples_somatic train; do
  src="$REPO_DIR/bazel-bin/deepvariant/$bin"
  [[ -f "$src" ]] && ln -sfn "$src" "$DV_HOME/bin/$bin"
done

info "Pointing $DV_HOME/venv -> $VENV"
ln -sfn "$VENV" "$DV_HOME/venv"

# scripts/benchmark.sh sources $DV_HOME/venv/bin/activate iff $DV_HOME/.env_type contains "venv"
echo venv > "$DV_HOME/.env_type"

# ── 4. Multiprocessing fork workaround ───────────────────────────────────────
# Python 3.8+ defaults to 'spawn' on macOS. make_examples uses multiprocessing.Pool
# to parallelise inside each shard. With Bazel --build_python_zip, each spawn-mode
# child re-execs the zip and unpacks it into a NEW Bazel.runfiles_* tmpdir, then
# tries to attach to the parent's named semaphores via _multiprocessing.SemLock._rebuild
# — which fails with FileNotFoundError. Forcing 'fork' avoids the re-exec.
#
# We can't change this via a normal env var, so write a sitecustomize.py into
# the venv that runs at every Python startup. Children inherit it.
SITE="$(python -c 'import site; print(site.getsitepackages()[0])')"
cat > "$SITE/sitecustomize.py" <<'EOF'
import os
import multiprocessing as _mp
try:
    _mp.set_start_method('fork', force=True)
except RuntimeError:
    pass
# fork() can deadlock against macOS Objective-C runtime if a class is in the
# middle of +initialize. CoreML/Metal/TF all link Objective-C libraries.
os.environ.setdefault('OBJC_DISABLE_INITIALIZE_FORK_SAFETY', 'YES')
EOF
info "sitecustomize.py installed: forces multiprocessing fork start method"

# ── 4b. Re-convert CoreML model with flexible batch size if needed ──────────
# The brew-installed `deepvariant_wgs.mlmodel` is converted with fixed batch=1.
# call_variants reduces --batch_size 1024 to 128 for CoreML and feeds a
# (128, 100, 221, 7) tensor → "MultiArray shape ... does not match (1, ...)"
# scripts/convert_model_coreml.py uses ct.RangeDim(1, 128) + EnumeratedShapes,
# producing a model that accepts every batch size we'll send.
MODEL_DIR="$DV_HOME/models/wgs"
MLMODEL="$MODEL_DIR/deepvariant_wgs.mlmodel"
NEEDS_RECONVERT=true
if [[ -f "$MLMODEL" ]]; then
  # Model is "flexible" if its description mentions a RangeDim/Enumerated shape
  # at the input. Look for "EnumeratedShapes" or RangeDim in the spec.
  if MLMODEL="$MLMODEL" python - <<'PY' 2>/dev/null
import os, sys, coremltools as ct
m = ct.models.MLModel(os.environ["MLMODEL"], compute_units=ct.ComputeUnit.CPU_ONLY)
multi = m.get_spec().description.input[0].type.multiArrayType
flex = multi.HasField('enumeratedShapes') or multi.HasField('shapeRange')
sys.exit(0 if flex else 1)
PY
  then NEEDS_RECONVERT=false
  fi
fi
if $NEEDS_RECONVERT; then
  info "Re-converting CoreML model with flexible batch size (1..128)"
  python scripts/convert_model_coreml.py --model_dir "$MODEL_DIR" 2>&1 | tail -8
else
  info "CoreML model already has flexible batch shape — skipping reconversion"
fi

# ── 5. Verify benchmark data is on disk (script will re-download if missing) ─
if [[ -f "$DATA_DIR/reference/GRCh38_no_alt_analysis_set.fasta" ]] \
   && [[ -f "$DATA_DIR/reference/GRCh38_no_alt_analysis_set.fasta.fai" ]] \
   && [[ -f "$DATA_DIR/input/HG003.novaseq.pcr-free.35x.dedup.grch38_no_alt.chr20.bam" ]] \
   && [[ -f "$DATA_DIR/input/HG003.novaseq.pcr-free.35x.dedup.grch38_no_alt.chr20.bam.bai" ]]; then
  info "Benchmark data present (skipping ~5 GB download)"
else
  info "Benchmark data missing — scripts/benchmark.sh will download (~5 GB)"
  info "If NCBI gunzip-streaming fails, see comments in this file: download .gz to disk first."
fi

# ── 6. Run ───────────────────────────────────────────────────────────────────
info "Launching scripts/benchmark.sh — runs=$RUNS, fast pipeline + CoreML, no accuracy"
cd "$REPO_DIR"
exec env \
  OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES \
  bash scripts/benchmark.sh \
    --runs "$RUNS" \
    --skip-accuracy \
    --fast-pipeline \
    --use-coreml
