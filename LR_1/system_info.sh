
#!/usr/bin/env bash

set -u

OUTPUT="${1:-system_info.txt}"

{
    echo "========================================"
    echo "SYSTEM INFORMATION"
    echo "========================================"
    echo "Date: $(date)"
    echo "Hostname: $(hostname)"
    echo "OS: $(uname -s)"
    echo "Kernel: $(uname -r)"
    echo "Architecture: $(uname -m)"
    echo

    echo "========================================"
    echo "OPERATING SYSTEM"
    echo "========================================"

    if [[ "$(uname -s)" == "Darwin" ]]; then
        sw_vers
    elif [[ -f /etc/os-release ]]; then
        cat /etc/os-release
    fi
    echo

    echo "========================================"
    echo "CPU"
    echo "========================================"

    if [[ "$(uname -s)" == "Darwin" ]]; then
        echo "CPU model:"
        sysctl -n machdep.cpu.brand_string 2>/dev/null || true

        echo "Logical CPUs:"
        sysctl -n hw.logicalcpu 2>/dev/null || true

        echo "Physical CPUs:"
        sysctl -n hw.physicalcpu 2>/dev/null || true

        echo "CPU frequency:"
        sysctl -n hw.cpufrequency 2>/dev/null || true

    elif command -v lscpu >/dev/null 2>&1; then
        lscpu
    else
        grep -m 1 "model name" /proc/cpuinfo 2>/dev/null || true
        echo "Logical CPUs: $(nproc 2>/dev/null || echo unknown)"
    fi
    echo

    echo "========================================"
    echo "MEMORY"
    echo "========================================"

    if [[ "$(uname -s)" == "Darwin" ]]; then
        echo "Total memory:"
        sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.2f GB\n", $1/1024/1024/1024}'
        vm_stat
    elif command -v free >/dev/null 2>&1; then
        free -h
    fi
    echo

    echo "========================================"
    echo "COMPILERS"
    echo "========================================"

    for compiler in g++ clang++; do
        if command -v "$compiler" >/dev/null 2>&1; then
            echo "$compiler:"
            "$compiler" --version | head -n 2
            echo "Path: $(command -v "$compiler")"
            echo
        fi
    done

    if [[ -n "${CXX:-}" ]]; then
        echo "CXX environment variable: $CXX"
    else
        echo "CXX environment variable: not set"
    fi
    echo

    echo "========================================"
    echo "OPENMP"
    echo "========================================"

    echo "OMP_NUM_THREADS=${OMP_NUM_THREADS:-not set}"
    echo "OMP_DYNAMIC=${OMP_DYNAMIC:-not set}"
    echo

    echo "========================================"
    echo "DISK"
    echo "========================================"

    df -h .
    echo

    echo "========================================"
    echo "END"
    echo "========================================"

} > "$OUTPUT"

echo "Информация сохранена в: $OUTPUT"

