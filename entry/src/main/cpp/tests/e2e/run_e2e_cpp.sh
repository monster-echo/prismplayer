#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CPP_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SHIM_DIR="${SCRIPT_DIR}/shims"
INC_DIR="${CPP_DIR}/include"

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "${BUILD_DIR}"' EXIT

CXX="/usr/bin/clang++"
CXXFLAGS=(
  -std=c++17
  -O2
  -pthread
  -Wall
  -Wextra
  -I"${SHIM_DIR}"
  -I"${INC_DIR}"
  -I"${SCRIPT_DIR}"
)

PROXY_SRCS=(
  "${SCRIPT_DIR}/e2e_proxy_cache_test.cpp"
  "${CPP_DIR}/disk_cache.cpp"
  "${CPP_DIR}/smb2_client.cpp"
  "${CPP_DIR}/stream_proxy.cpp"
)
if [[ -f "${CPP_DIR}/tls_socket.cpp" ]]; then
  PROXY_SRCS+=("${CPP_DIR}/tls_socket.cpp")
fi

SMB_DISC_SRCS=(
  "${SCRIPT_DIR}/e2e_smb_disc_contract_test.cpp"
  "${CPP_DIR}/smb2_client.cpp"
)

MEDIA_DSP_SRCS=(
  "${SCRIPT_DIR}/e2e_media_dsp_test.cpp"
)
if [[ -f "${CPP_DIR}/bitmap_subtitle_decoder.cpp" ]]; then
  MEDIA_DSP_SRCS+=("${CPP_DIR}/bitmap_subtitle_decoder.cpp")
fi
if [[ -f "${CPP_DIR}/metadata_probe.cpp" ]]; then
  MEDIA_DSP_SRCS+=("${CPP_DIR}/metadata_probe.cpp")
fi

echo "[E2E-1] Compiling host C++17 native E2E suites..."
"${CXX}" "${CXXFLAGS[@]}" "${PROXY_SRCS[@]}" -o "${BUILD_DIR}/e2e_proxy_cache_test"
"${CXX}" "${CXXFLAGS[@]}" "${SMB_DISC_SRCS[@]}" -o "${BUILD_DIR}/e2e_smb_disc_contract_test"
"${CXX}" "${CXXFLAGS[@]}" "${MEDIA_DSP_SRCS[@]}" -o "${BUILD_DIR}/e2e_media_dsp_test"
echo "[E2E-1] Compilation succeeded with zero errors."

TOTAL_CASES=0
TOTAL_PASSED=0
TOTAL_FAILED=0
TOTAL_T1=0
TOTAL_T2=0
TOTAL_T3=0
TOTAL_T4=0
ANY_EXIT_ERR=0

for BIN in e2e_proxy_cache_test e2e_smb_disc_contract_test e2e_media_dsp_test; do
  OUT_FILE="${BUILD_DIR}/${BIN}.out"
  set +e
  TMPDIR="${BUILD_DIR}" "${BUILD_DIR}/${BIN}" > "${OUT_FILE}" 2>&1
  RC=$?
  set -e
  cat "${OUT_FILE}"
  if [[ ${RC} -ne 0 ]]; then
    ANY_EXIT_ERR=1
  fi

  SUMMARY_LINE="$(grep '^SUMMARY ' "${OUT_FILE}" | tail -n 1 || true)"
  if [[ -n "${SUMMARY_LINE}" ]]; then
    t="$(echo "${SUMMARY_LINE}" | sed -n 's/.*total=\([0-9]*\).*/\1/p')"
    p="$(echo "${SUMMARY_LINE}" | sed -n 's/.*passed=\([0-9]*\).*/\1/p')"
    f="$(echo "${SUMMARY_LINE}" | sed -n 's/.*failed=\([0-9]*\).*/\1/p')"
    t1="$(echo "${SUMMARY_LINE}" | sed -n 's/.*T1=\([0-9]*\).*/\1/p')"
    t2="$(echo "${SUMMARY_LINE}" | sed -n 's/.*T2=\([0-9]*\).*/\1/p')"
    t3="$(echo "${SUMMARY_LINE}" | sed -n 's/.*T3=\([0-9]*\).*/\1/p')"
    t4="$(echo "${SUMMARY_LINE}" | sed -n 's/.*T4=\([0-9]*\).*/\1/p')"
    TOTAL_CASES=$((TOTAL_CASES + ${t:-0}))
    TOTAL_PASSED=$((TOTAL_PASSED + ${p:-0}))
    TOTAL_FAILED=$((TOTAL_FAILED + ${f:-0}))
    TOTAL_T1=$((TOTAL_T1 + ${t1:-0}))
    TOTAL_T2=$((TOTAL_T2 + ${t2:-0}))
    TOTAL_T3=$((TOTAL_T3 + ${t3:-0}))
    TOTAL_T4=$((TOTAL_T4 + ${t4:-0}))
  else
    ANY_EXIT_ERR=1
  fi
done

echo "============================================================"
echo "E2E-1 OVERALL: total=${TOTAL_CASES} passed=${TOTAL_PASSED} failed=${TOTAL_FAILED} (T1=${TOTAL_T1} T2=${TOTAL_T2} T3=${TOTAL_T3} T4=${TOTAL_T4})"
echo "============================================================"

if [[ ${ANY_EXIT_ERR} -ne 0 || ${TOTAL_FAILED} -ne 0 || ${TOTAL_CASES} -lt 45 ]]; then
  echo "[E2E-1] FAILED (exit_err=${ANY_EXIT_ERR}, failed=${TOTAL_FAILED}, total=${TOTAL_CASES})"
  exit 1
fi

echo "[E2E-1] ALL PASSED (${TOTAL_PASSED}/${TOTAL_CASES} >= 45)."
exit 0
