#!/usr/bin/env bash
#
# Переносимый бенчмарк OpenMP-программы labA_07.
#
# Работает на Ubuntu (g++, -fopenmp) и на macOS (clang++, libomp из Homebrew).
# Совместим с системным bash 3.2 в macOS, поэтому НЕ использует
# mapfile, readarray и declare -A.
#
# Форматы CSV совпадают с run_benchmarks_portable.py и с теми файлами,
# которые читает OpenMP_Report/results/prepare_graphs.py:
#
#   raw_results.csv
#       size,mode,threads,time_seconds
#   summary_results.csv
#       size,seq_time_seconds,par_<N>_time_seconds,speedup_<N>,efficiency_<N>,...
#
# Примеры:
#   ./run_benchmarks_portable.sh
#   ./run_benchmarks_portable.sh --repeats 3 --output results_ubuntu
#   ./run_benchmarks_portable.sh --sizes 100 250 --threads 1 2 4
#   ./run_benchmarks_portable.sh --report-dir OpenMP_Report/results

set -euo pipefail

# Фиксируем формат чисел с десятичной точкой: без этого awk в русской
# локали печатает 0,0043 вместо 0.0043 и ломает CSV (в field time_seconds
# появляется лишняя запятая).
export LC_ALL=C

# --------------------------------------------------
# Значения по умолчанию
# --------------------------------------------------

SOURCE="labA_07.cpp"
OPT_LEVEL="O2"
SIZES_STR="100 250 500 1000 1500"
THREADS_STR=""
NO_ASK=0
REPEATS=1
OUT_DIR=""
REPORT_DIR=""
CXX_ARG=""

usage() {
    cat <<'USAGE'
Использование: run_benchmarks_portable.sh [опции]

  --source FILE          исходный C++ файл (по умолчанию labA_07.cpp)
  --compiler CMD         компилятор: g++, clang++ (по умолчанию сам)
  --sizes N [N ...]      размеры матриц
  --threads SPEC         количество потоков:
                           auto          подобрать по числу CPU
                           all           все значения от 1 до числа CPU
                           1 2 4 8 10    перечисление
                           1,2,4,8,10    перечисление через запятую
                           1-10          диапазон
                           1-10:2        диапазон с шагом
                         Без этого флага скрипт спросит в интерактивном режиме
  --no-ask               не задавать вопросов: использовать автоопределение
  --optimization LVL     O0, O1, O2, O3, Ofast (по умолчанию O2)
  --repeats N            повторов на измерение, берётся минимум (по умолчанию 1)
  --output DIR           каталог для результатов
  --report-dir DIR       дополнительно записать measurements.csv и summary.csv
  -h, --help             эта справка
USAGE
}

# --------------------------------------------------
# Разбор аргументов
# --------------------------------------------------

while [[ $# -gt 0 ]]; do
    case "$1" in
        --source)
            SOURCE="$2"; shift 2 ;;
        --compiler)
            CXX_ARG="$2"; shift 2 ;;
        --sizes)
            shift
            SIZES_STR=""
            while [[ $# -gt 0 && "$1" =~ ^[0-9]+$ ]]; do
                SIZES_STR="$SIZES_STR $1"; shift
            done
            SIZES_STR="${SIZES_STR# }" ;;
        --threads)
            shift
            THREADS_STR=""
            while [[ $# -gt 0 && "$1" != --* ]]; do
                THREADS_STR="$THREADS_STR $1"; shift
            done
            THREADS_STR="${THREADS_STR# }" ;;
        --no-ask)
            NO_ASK=1; shift ;;
        --optimization)
            OPT_LEVEL="$2"; shift 2 ;;
        --repeats)
            REPEATS="$2"; shift 2 ;;
        --output)
            OUT_DIR="$2"; shift 2 ;;
        --report-dir)
            REPORT_DIR="$2"; shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "Ошибка: неизвестный аргумент: $1" >&2
            usage >&2
            exit 1 ;;
    esac
done

case "$OPT_LEVEL" in
    O0|O1|O2|O3|Ofast) ;;
    *)
        echo "Ошибка: допустимые уровни оптимизации: O0, O1, O2, O3, Ofast" >&2
        exit 1 ;;
esac

if ! [[ "$REPEATS" =~ ^[0-9]+$ ]] || (( REPEATS < 1 )); then
    echo "Ошибка: --repeats должно быть целым числом >= 1" >&2
    exit 1
fi

if [[ ! -f "$SOURCE" ]]; then
    echo "Ошибка: файл $SOURCE не найден." >&2
    exit 1
fi

# --------------------------------------------------
# Число логических процессоров
# --------------------------------------------------

get_cpu_count() {
    local n=""

    if command -v nproc >/dev/null 2>&1; then
        n=$(nproc 2>/dev/null || true)
        if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then
            echo "$n"; return
        fi
    fi

    if command -v sysctl >/dev/null 2>&1; then
        n=$(sysctl -n hw.logicalcpu 2>/dev/null || true)
        if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then
            echo "$n"; return
        fi
        n=$(sysctl -n hw.ncpu 2>/dev/null || true)
        if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then
            echo "$n"; return
        fi
    fi

    if command -v getconf >/dev/null 2>&1; then
        n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)
        if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then
            echo "$n"; return
        fi
    fi

    echo 1
}

CPU_COUNT=$(get_cpu_count)

if ! [[ "$CPU_COUNT" =~ ^[0-9]+$ ]] || (( CPU_COUNT < 1 )); then
    echo "Ошибка: не удалось определить число процессоров." >&2
    exit 1
fi

# --------------------------------------------------
# Наборы потоков и размеров
# --------------------------------------------------

# Разбирает спецификацию потоков и печатает отсортированный список.
# Поддерживаются формы: auto, all, "1 2 4", "1,2,4", "1-10", "1-10:2".
# Интерактивно спрашивает, как задать количество потоков.
# Печатает спецификацию в stdout (пустая строка = автоопределение).
ask_thread_spec() {
    local cpu="$1"
    local default_spec
    default_spec=$(printf '%s\n' 1 2 4 8 "$((cpu / 2))" "$cpu" |
        awk -v max="$cpu" '$1 >= 1 && $1 <= max' |
        sort -n -u | tr '\n' ' ')
    default_spec="${default_spec% }"

    {
        echo
        echo "============================================================"
        echo "КАК ЗАДАТЬ КОЛИЧЕСТВО ПОТОКОВ?"
        echo "============================================================"
        echo "  Обнаружено логических процессоров: $cpu"
        echo
        echo "  1) Автоматически (по числу ядер)"
        echo "     -> $default_spec"
        echo "  2) Ввести вручную (например: 1, 2, 4, 8, 10)"
        echo "  3) Все значения от 1 до числа ядер"
        echo
    } >&2

    while true; do
        printf 'Выбор [1/2/3, по умолчанию 1]: ' >&2

        if ! IFS= read -r answer; then
            echo "Ввод недоступен, используется автоматический режим." >&2
            echo ""
            return 0
        fi

        case "$answer" in
            ""|1)
                echo "Выбрано: автоматически -> $default_spec" >&2
                echo ""
                return 0 ;;
            3)
                echo "Выбрано: все значения 1..$cpu" >&2
                echo "all"
                return 0 ;;
            2)
                printf 'Введите количество потоков (например 1,2,4,8,10 или 1-10): ' >&2

                if ! IFS= read -r raw; then
                    echo "Ввод недоступен, используется автоматический режим." >&2
                    echo ""
                    return 0
                fi

                if [[ -z "$raw" ]]; then
                    echo "Пустой ввод, используется автоматический режим." >&2
                    echo ""
                    return 0
                fi

                echo "$raw"
                return 0 ;;
            *)
                echo "Пожалуйста, введите 1, 2 или 3." >&2 ;;
        esac
    done
}

parse_thread_spec() {
    local spec="$1"
    local cpu="$2"
    local tokens=()
    local result=()
    local token lowered bounds low high step

    # Запятые превращаем в пробелы.
    read -r -a tokens <<< "${spec//,/ }"

    if [[ ${#tokens[@]} -eq 0 ]]; then
        # По умолчанию — автонабор.
        printf '%s\n' 1 2 4 8 "$((cpu / 2))" "$cpu" |
            awk -v max="$cpu" '$1 >= 1 && $1 <= max' |
            sort -n -u
        return 0
    fi

    for token in ${tokens[@]+"${tokens[@]}"}; do
        lowered=$(printf '%s' "$token" | tr '[:upper:]' '[:lower:]')

        case "$lowered" in
            auto)
                if [[ ${#tokens[@]} -gt 1 ]]; then
                    echo "Ошибка: 'auto' нельзя сочетать с другими значениями" >&2
                    return 1
                fi
                printf '%s\n' 1 2 4 8 "$((cpu / 2))" "$cpu" |
                    awk -v max="$cpu" '$1 >= 1 && $1 <= max' |
                    sort -n -u
                return 0 ;;
            all)
                result+=($(seq 1 "$cpu"))
                continue ;;
        esac

        if [[ "$lowered" == *-* || "$lowered" == *:* ]]; then
            # Диапазон: low-high или low-high:step
            step=1

            if [[ "$lowered" == *:* ]]; then
                bounds="${lowered%%:*}"
                step="${lowered#*:}"
            else
                bounds="$lowered"
            fi

            low="${bounds%%-*}"
            high="${bounds#*-}"

            if ! [[ "$low" =~ ^[0-9]+$ ]]; then
                echo "Ошибка: некорректный диапазон потоков: $token" >&2
                return 1
            fi

            if [[ -z "$high" ]]; then
                high="$cpu"
            elif ! [[ "$high" =~ ^[0-9]+$ ]]; then
                echo "Ошибка: некорректный диапазон потоков: $token" >&2
                return 1
            fi

            if ! [[ "$step" =~ ^[0-9]+$ ]] || (( step < 1 )); then
                echo "Ошибка: шаг диапазона должен быть >= 1: $token" >&2
                return 1
            fi

            if (( low < 1 || high < low )); then
                echo "Ошибка: некорректный диапазон потоков: $token" >&2
                return 1
            fi

            result+=($(seq "$low" "$step" "$high"))
            continue
        fi

        if ! [[ "$lowered" =~ ^[0-9]+$ ]]; then
            echo "Ошибка: некорректное количество потоков: $token" >&2
            return 1
        fi

        if (( lowered < 1 )); then
            echo "Ошибка: количество потоков должно быть положительным: $token" >&2
            return 1
        fi

        result+=("$lowered")
    done

    if [[ ${#result[@]} -eq 0 ]]; then
        echo "Ошибка: не удалось разобрать список потоков" >&2
        return 1
    fi

    printf '%s\n' "${result[@]}" | sort -n -u
}

if [[ -z "$THREADS_STR" && "$NO_ASK" -eq 0 && -t 0 ]]; then
    THREADS_STR=$(ask_thread_spec "$CPU_COUNT")
fi

if ! THREAD_SPEC_OUT=$(parse_thread_spec "$THREADS_STR" "$CPU_COUNT"); then
    exit 1
fi

THREAD_LIST=()
while IFS= read -r line; do
    [[ -n "$line" ]] && THREAD_LIST+=("$line")
done <<< "$THREAD_SPEC_OUT"

if [[ ${#THREAD_LIST[@]} -eq 0 ]]; then
    echo "Ошибка: не выбрано ни одного количества потоков." >&2
    exit 1
fi

for t in ${THREAD_LIST[@]+"${THREAD_LIST[@]}"}; do
    if (( t < 1 )); then
        echo "Ошибка: количество потоков должно быть положительным: $t" >&2
        exit 1
    fi
    if (( t > CPU_COUNT )); then
        echo "Предупреждение: потоков $t больше, чем логических CPU ($CPU_COUNT)" >&2
    fi
done

SIZE_LIST=()
for s in $SIZES_STR; do
    if ! [[ "$s" =~ ^[0-9]+$ ]] || (( s <= 0 )); then
        echo "Ошибка: некорректный размер матрицы: $s" >&2
        exit 1
    fi
    SIZE_LIST+=("$s")
done

if [[ ${#SIZE_LIST[@]} -eq 0 ]]; then
    echo "Ошибка: не задано ни одного размера матрицы." >&2
    exit 1
fi

# --------------------------------------------------
# Компилятор
# --------------------------------------------------

detect_compiler() {
    local c=""

    if [[ -n "$CXX_ARG" ]]; then
        if command -v "${CXX_ARG%% *}" >/dev/null 2>&1; then
            echo "$CXX_ARG"; return
        fi
        echo ""; return
    fi

    if [[ -n "${CXX:-}" ]] && command -v "${CXX%% *}" >/dev/null 2>&1; then
        echo "$CXX"; return
    fi

    local candidates
    case "$(uname -s)" in
        Darwin) candidates="clang++ g++ g++-14 g++-13 g++-12" ;;
        *)      candidates="g++ clang++" ;;
    esac

    for c in $candidates; do
        if command -v "$c" >/dev/null 2>&1; then
            echo "$c"; return
        fi
    done

    echo ""
}

CXX_BIN=$(detect_compiler)

if [[ -z "$CXX_BIN" ]]; then
    echo "Ошибка: компилятор C++ не найден." >&2
    echo "  macOS:  xcode-select --install ; brew install libomp" >&2
    echo "  Ubuntu: sudo apt install build-essential" >&2
    exit 1
fi

# На macOS g++ — это тот же clang, поэтому смотрим на --version.
is_clang() {
    "$1" --version 2>/dev/null | head -n 1 | grep -qi clang
}

find_homebrew_prefix() {
    local prefix=""

    if command -v brew >/dev/null 2>&1; then
        prefix=$(brew --prefix 2>/dev/null || true)
    fi
    if [[ -z "$prefix" && -d /opt/homebrew ]]; then
        prefix=/opt/homebrew
    fi
    if [[ -z "$prefix" && -d /usr/local ]]; then
        prefix=/usr/local
    fi

    echo "$prefix"
}

OPENMP_FLAGS=()

if [[ "$(uname -s)" == "Darwin" ]] && is_clang "$CXX_BIN"; then
    PREFIX=$(find_homebrew_prefix)
    OPENMP_FLAGS=(-Xpreprocessor -fopenmp)

    if [[ -n "$PREFIX" && -d "$PREFIX/opt/libomp" ]]; then
        OPENMP_FLAGS+=("-I$PREFIX/opt/libomp/include" "-L$PREFIX/opt/libomp/lib")
    else
        echo "Предупреждение: libomp не найден (brew install libomp)." >&2
    fi

    OPENMP_FLAGS+=(-lomp)
else
    OPENMP_FLAGS=(-fopenmp)
fi

# --------------------------------------------------
# Каталоги результатов
# --------------------------------------------------

if [[ -z "$OUT_DIR" ]]; then
    case "$(uname -s)" in
        Darwin) PLATFORM_TAG="macos" ;;
        *)      PLATFORM_TAG="linux" ;;
    esac
    OUT_DIR="benchmark_results_${OPT_LEVEL}_${PLATFORM_TAG}"
fi

mkdir -p "$OUT_DIR"

EXECUTABLE="$OUT_DIR/labA_07"
RAW_CSV="$OUT_DIR/raw_results.csv"
SUMMARY_CSV="$OUT_DIR/summary_results.csv"

echo "========================================"
echo "OPENMP BENCHMARK (bash)"
echo "========================================"
echo "ОС: $(uname -s)"
echo "Bash: $BASH_VERSION"
echo "Компилятор: $CXX_BIN"
"$CXX_BIN" --version | head -n 1
echo "Флаги OpenMP: ${OPENMP_FLAGS[*]}"
echo "Оптимизация: -$OPT_LEVEL"
echo "Логических CPU: $CPU_COUNT"
echo "Потоки: ${THREAD_LIST[*]}"
echo "Размеры матриц: ${SIZE_LIST[*]}"
echo "Повторов на измерение: $REPEATS"
echo "Результаты: $OUT_DIR"
echo "========================================"

# --------------------------------------------------
# Компиляция
# --------------------------------------------------

echo
echo "Компиляция:"
echo "$CXX_BIN -std=c++17 -$OPT_LEVEL ${OPENMP_FLAGS[*]} $SOURCE -o $EXECUTABLE"

"$CXX_BIN" \
    -std=c++17 \
    "-$OPT_LEVEL" \
    "${OPENMP_FLAGS[@]}" \
    "$SOURCE" \
    -o "$EXECUTABLE"

echo "Компиляция завершена."

# --------------------------------------------------
# Заголовки CSV
# --------------------------------------------------

echo "size,mode,threads,time_seconds" > "$RAW_CSV"

SUMMARY_HEADER="size,seq_time_seconds"
for t in ${THREAD_LIST[@]+"${THREAD_LIST[@]}"}; do
    SUMMARY_HEADER="$SUMMARY_HEADER,par_${t}_time_seconds,speedup_${t},efficiency_${t}"
done
printf '%s\n' "$SUMMARY_HEADER" > "$SUMMARY_CSV"

# --------------------------------------------------
# Запуск и измерение
# --------------------------------------------------

run_check() {
    local size="$1"
    local threads="$2"
    local output

    echo
    echo "Проверка корректности: размер $size, потоков $threads"

    set +e
    output=$(OMP_NUM_THREADS="$threads" OMP_DYNAMIC=FALSE \
             "$EXECUTABLE" check "$size" 2>&1)
    local status=$?
    set -e

    printf '%s\n' "$output"

    if (( status != 0 )); then
        echo "Ошибка: проверка корректности не пройдена (size=$size)" >&2
        exit 1
    fi

    case "$output" in
        *"не совпадают"*)
            echo "Ошибка: результаты не совпадают (size=$size, threads=$threads)" >&2
            exit 1 ;;
    esac
}

# Печатает минимальное время из REPEATS запусков.
measure() {
    local mode="$1"
    local size="$2"
    local threads="$3"
    local output
    local value
    local best=""
    local attempt=1

    while (( attempt <= REPEATS )); do
        set +e
        output=$(OMP_NUM_THREADS="$threads" OMP_DYNAMIC=FALSE \
                 "$EXECUTABLE" "$mode" "$size" 2>&1)
        local status=$?
        set -e

        if (( status != 0 )); then
            echo "Ошибка запуска: mode=$mode, size=$size, threads=$threads" >&2
            printf '%s\n' "$output" >&2
            exit 1
        fi

        set +e
        value=$(printf '%s\n' "$output" |
            grep -Eo 'TIME_SECONDS=[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?' |
            tail -n 1 |
            cut -d '=' -f 2)
        set -e

        if [[ -z "$value" ]]; then
            echo "Ошибка: TIME_SECONDS не найден в выводе программы." >&2
            printf '%s\n' "$output" >&2
            exit 1
        fi

        echo "  запуск $attempt/$REPEATS: ${value} с" >&2

        if [[ -z "$best" ]]; then
            best="$value"
        else
            best=$(awk -v a="$best" -v b="$value" 'BEGIN{print (b<a)?b:a}')
        fi

        attempt=$((attempt + 1))
    done

    if (( REPEATS > 1 )); then
        echo "  минимум: ${best} с" >&2
    fi

    printf '%s\n' "$best"
}

# --------------------------------------------------
# Основной цикл
# --------------------------------------------------

for size in "${SIZE_LIST[@]}"; do

    echo
    echo "========================================"
    echo "РАЗМЕР МАТРИЦЫ: ${size}x${size}"
    echo "========================================"

    MAX_THREADS="${THREAD_LIST[$((${#THREAD_LIST[@]} - 1))]}"
    run_check "$size" "$MAX_THREADS"

    echo
    echo "Последовательная версия..."
    SEQ_TIME=$(measure seq "$size" 1)
    printf '%s,seq,1,%s\n' \
        "$size" "$(awk -v v="$SEQ_TIME" 'BEGIN{printf "%.8g", v}')" >> "$RAW_CSV"

    SUMMARY_ROW="$size,$(awk -v v="$SEQ_TIME" 'BEGIN{printf "%.8f", v}')"

    for threads in ${THREAD_LIST[@]+"${THREAD_LIST[@]}"}; do

        echo
        echo "Параллельная версия: $threads потоков..."
        PAR_TIME=$(measure par "$size" "$threads")

        printf '%s,par,%s,%s\n' \
            "$size" "$threads" \
            "$(awk -v v="$PAR_TIME" 'BEGIN{printf "%.8g", v}')" >> "$RAW_CSV"

        values=$(awk -v seq="$SEQ_TIME" -v par="$PAR_TIME" -v t="$threads" 'BEGIN{
            speedup = seq / par
            efficiency = speedup / t
            printf "%.8f,%.6f,%.6f", par, speedup, efficiency
        }')

        SUMMARY_ROW="$SUMMARY_ROW,$values"
    done

    printf '%s\n' "$SUMMARY_ROW" >> "$SUMMARY_CSV"
done

# --------------------------------------------------
# Копии под именами для отчёта
# --------------------------------------------------

if [[ -n "$REPORT_DIR" ]]; then
    mkdir -p "$REPORT_DIR"
    cp "$RAW_CSV" "$REPORT_DIR/measurements.csv"
    cp "$SUMMARY_CSV" "$REPORT_DIR/summary.csv"
fi

echo
echo "========================================"
echo "ТЕСТИРОВАНИЕ ЗАВЕРШЕНО"
echo "========================================"
echo "Исходные результаты: $RAW_CSV"
echo "Сводная таблица: $SUMMARY_CSV"

if [[ -n "$REPORT_DIR" ]]; then
    echo "Для отчёта: $REPORT_DIR/measurements.csv"
    echo "Для отчёта: $REPORT_DIR/summary.csv"
fi

echo "========================================"
