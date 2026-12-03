#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

JAVA="${JAVA:-/opt/homebrew/opt/openjdk@21/bin/java}"
command -v "$JAVA" >/dev/null 2>&1 || JAVA=java
JAR="${TLA2TOOLS_JAR:-.tlc/tla2tools-1.7.4.jar}"
SHA=bee4a54f3ee3d4afc347c3240ec2d9e93b075104

mkdir -p .tlc
if [ ! -f "$JAR" ]; then
  curl -fL https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o "$JAR.part"
  printf '%s  %s\n' "$SHA" "$JAR.part" | shasum -a 1 -c -
  mv "$JAR.part" "$JAR"
fi
printf '%s  %s\n' "$SHA" "$JAR" | shasum -a 1 -c -

tlc() { "$JAVA" -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 1 "$@"; }
genmc() { docker run --rm -v "$PWD":/work -w /work "${GENMC_IMAGE:-genmc/genmc}" genmc "$@"; }
command -v docker >/dev/null 2>&1 || { echo 'docker is required for GenMC' >&2; exit 1; }
HERD_IMAGE="${HERD_IMAGE:-mpsc-herd7:7.58}"
HERD_CAT="${HERD_CAT:-/home/opam/.opam/5.2/share/herdtools7/herd/aarch64.cat}"
docker image inspect "$HERD_IMAGE" >/dev/null 2>&1 || \
  docker build -t "$HERD_IMAGE" -f tools/herd7.Dockerfile tools
herd7() { docker run --rm -v "$PWD":/work -w /work "$HERD_IMAGE" herd7 -cat "$HERD_CAT" "$@"; }
HERD_MIPS_CAT="${HERD_MIPS_CAT:-/home/opam/.opam/5.2/share/herdtools7/herd/mips-tso.cat}"
herd7_mips() { docker run --rm -v "$PWD":/work -w /work "$HERD_IMAGE" herd7 -cat "$HERD_MIPS_CAT" "$@"; }

echo '== TLA+ safety and liveness =='
tlc -metadir .tlc/good -config MPSCLog.cfg MPSCLog > .tlc/good.log
grep -q 'Model checking completed. No error has been found.' .tlc/good.log

echo '== TLA+ broken-model counterexample =='
if tlc -metadir .tlc/bad -config MPSCLog-Broken.cfg MPSCLog > .tlc/broken.log 2>&1; then
  echo 'Broken model unexpectedly passed' >&2
  exit 1
fi
grep -q 'Invariant FIFO is violated' .tlc/broken.log

echo '== TLA+ replay snapshots =='
tlc -metadir .tlc/replay -config MPSCReplay.cfg MPSCReplay > .tlc/replay.log

echo '== C11 GenMC RC11 (bounded) =='
genmc -rc11 --disable-estimation -- -std=c11 -O0 c/genmc_mpsc.c > .tlc/genmc.log 2>&1
grep -q 'Verification complete.' .tlc/genmc.log
grep -q 'No errors were detected.' .tlc/genmc.log
if genmc -rc11 --disable-estimation -- -std=c11 -O0 c/genmc_mp_bad.c > .tlc/genmc-bad.log 2>&1; then
  echo 'GenMC negative control unexpectedly passed' >&2
  exit 1
fi
grep -qE 'Non-atomic race|Safety violation' .tlc/genmc-bad.log


echo '== AArch64 herd7 litmus (formal model) =='
herd7 aarch64/mpsc-publish-stlr-ldar.litmus > .tlc/herd-publish-stlr-ldar.log
grep -q 'Observation MPSC-Publish-STLR-LDAR Never' .tlc/herd-publish-stlr-ldar.log
herd7 aarch64/mpsc-publish-relaxed.litmus > .tlc/herd-publish-relaxed.log
grep -q 'Observation MPSC-Publish-Relaxed Sometimes' .tlc/herd-publish-relaxed.log
herd7 aarch64/mpsc-reuse-stlr-ldar.litmus > .tlc/herd-reuse-stlr-ldar.log
grep -q 'Observation MPSC-Reuse-STLR-LDAR Never' .tlc/herd-reuse-stlr-ldar.log
herd7 aarch64/mpsc-reuse-relaxed.litmus > .tlc/herd-reuse-relaxed.log
grep -q 'Observation MPSC-Reuse-Relaxed Sometimes' .tlc/herd-reuse-relaxed.log

echo '== MIPS herd7 litmus (mips-tso.cat, TSO-style) =='
herd7_mips mips/mpsc-publish-sync.litmus > .tlc/herd-mips-publish-sync.log
grep -q 'Observation MPSC-Publish-SYNC Never' .tlc/herd-mips-publish-sync.log
herd7_mips mips/mpsc-publish-relaxed.litmus > .tlc/herd-mips-publish-relaxed.log
grep -q 'Observation MPSC-Publish-Relaxed Never' .tlc/herd-mips-publish-relaxed.log
herd7_mips mips/mpsc-reuse-sync.litmus > .tlc/herd-mips-reuse-sync.log
grep -q 'Observation MPSC-Reuse-SYNC Never' .tlc/herd-mips-reuse-sync.log
herd7_mips mips/mpsc-reuse-no-sync.litmus > .tlc/herd-mips-reuse-no-sync.log
grep -q 'Observation MPSC-Reuse-NoSYNC Never' .tlc/herd-mips-reuse-no-sync.log

echo '== C11 ThreadSanitizer tests =='
cc -std=c11 -Wall -Wextra -Werror -g -O1 -fsanitize=thread -pthread \
  c/test_mpsc.c c/mpsc_log.c -o .tlc/c-test
export TSAN_OPTIONS=halt_on_error=1
perl -e 'alarm 20; exec @ARGV or die $!' .tlc/c-test > .tlc/c.log
grep -q 'c-ok' .tlc/c.log

echo '== Rust ThreadSanitizer tests =='
TARGET="$(rustc --print host-tuple)"
TCSA="$(rustc --print target-libdir)/librustc-nightly_rt.tsan.dylib"
HOSTTSAN="$(clang --print-file-name=libclang_rt.tsan_osx_dynamic.dylib)"
rustc --edition=2021 --test --target "$TARGET" -Zsanitizer=thread \
  -Copt-level=1 -g -C link-arg=-Wl,-headerpad_max_install_names \
  rust/src/lib.rs -o .tlc/rust-test
if [ -f "$HOSTTSAN" ]; then
  install_name_tool -change @rpath/librustc-nightly_rt.tsan.dylib \
    @rpath/libclang_rt.tsan_osx_dynamic.dylib .tlc/rust-test
  install_name_tool -add_rpath "$(dirname "$HOSTTSAN")" .tlc/rust-test
else
  echo 'Host TSan runtime missing; using bundled runtime' >&2
  install_name_tool -add_rpath "$(dirname "$TCSA")" .tlc/rust-test
fi
perl -e 'alarm 20; exec @ARGV or die $!' .tlc/rust-test --nocapture --test-threads=1 > .tlc/rust.log
grep -qE 'test result: ok\. [0-9]+ passed; 0 failed' .tlc/rust.log

echo '== Trace equality =='
for name in replay c rust; do
  case "$name" in
    replay) src=.tlc/replay.log ;;
    c) src=.tlc/c.log ;;
    rust) src=.tlc/rust.log ;;
  esac
  grep -Eo '<<[[:blank:]]*[0-9]+([[:blank:]]*,[[:blank:]]*[0-9]+){6}[[:blank:]]*>>' "$src" \
    | tr -d '[:blank:]' > ".tlc/$name.trace"
  test "$(wc -l < ".tlc/$name.trace")" -eq 9
done
diff -u .tlc/replay.trace .tlc/c.trace
diff -u .tlc/replay.trace .tlc/rust.trace

echo 'ALL CHECKS PASSED'
