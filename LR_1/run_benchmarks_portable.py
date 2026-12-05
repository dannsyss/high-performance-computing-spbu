#!/usr/bin/env python3
"""Переносимый бенчмарк OpenMP-программы labA_07.

Работает и на Linux (Ubuntu), и на macOS: сам определяет компилятор
и правильные флаги OpenMP, поэтому один и тот же запуск даёт валидные
CSV на обеих платформах.

Форматы выходных файлов повторяют уже используемые в отчёте:

  raw_results.csv
      size,mode,threads,time_seconds

  summary_results.csv
      size,seq_time_seconds,par_<N>_time_seconds,speedup_<N>,efficiency_<N>,...

  measurements.csv / summary.csv
      те же данные под именами, которые читает
      OpenMP_Report/results/prepare_graphs.py (записываются с --report-dir).

Требуется только python3 и компилятор C++ (g++ или clang++).

Количество потоков задаётся одним из способов:

    --threads auto        подобрать набор по числу CPU (по умолчанию)
    --threads all         все значения от 1 до числа CPU
    --threads 1 2 4 8 10  перечисление
    --threads 1,2,4,8,10  перечисление через запятую
    --threads 1-10        диапазон
    --threads 1-10:2      диапазон с шагом
"""

import argparse
import csv
import os
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

DEFAULT_SIZES = [100, 250, 500, 1000, 1500]
DEFAULT_OPTIMIZATION = "O2"
OPTIMIZATIONS = ["O0", "O1", "O2", "O3", "Ofast"]

TIME_RE = re.compile(
    r"TIME_SECONDS=([0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)"
)


# --------------------------------------------------
# Определение окружения
# --------------------------------------------------

def detect_cpu_count():
    """Число доступных логических процессоров."""
    if hasattr(os, "sched_getaffinity"):
        try:
            return len(os.sched_getaffinity(0))
        except OSError:
            pass
    return os.cpu_count() or 1


def detect_default_threads(cpu_count):
    """Набор потоков, который используется в режиме auto.

    Кандидаты: 1, 2, 4, 8, половина ядер и все ядра.
    Значения больше числа CPU отбрасываются.
    """
    candidates = {1, 2, 4, 8, cpu_count // 2, cpu_count}
    return sorted(t for t in candidates if 1 <= t <= cpu_count)


def parse_thread_spec(values, cpu_count):
    """Разбирает спецификацию количества потоков.

    Поддерживаются формы:

        auto                  автоматический набор по числу CPU
        all                   все значения от 1 до числа CPU
        1 2 4 8 10            перечисление через пробел
        1,2,4,8,10            перечисление через запятую
        1-10                  диапазон включительно
        1-10:2                диапазон с шагом 2
        1,2,4,8,10-12         смешанная запись

    Возвращает отсортированный список уникальных значений.
    """
    if values is None:
        return detect_default_threads(cpu_count)

    tokens = []
    for value in values:
        tokens.extend(part for part in str(value).replace(",", " ").split() if part)

    if not tokens:
        return detect_default_threads(cpu_count)

    auto_requested = [t for t in tokens if t.lower() == "auto"]

    if auto_requested:
        if len(tokens) > 1:
            raise ValueError(
                "Ключевое слово 'auto' нельзя сочетать с другими значениями"
            )
        return detect_default_threads(cpu_count)

    result = set()

    for token in tokens:
        lowered = token.lower()

        if lowered == "all":
            result.update(range(1, cpu_count + 1))
            continue

        if "-" in token:
            bounds, _, step_text = token.partition(":")
            low_text, _, high_text = bounds.partition("-")

            try:
                low = int(low_text)
                high = int(high_text) if high_text else cpu_count
                step = int(step_text) if step_text else 1
            except ValueError:
                raise ValueError(f"Некорректный диапазон потоков: {token}")

            if step < 1:
                raise ValueError(f"Шаг диапазона должен быть >= 1: {token}")
            if low < 1 or high < low:
                raise ValueError(f"Некорректный диапазон потоков: {token}")

            result.update(range(low, high + 1, step))
            continue

        try:
            thread_count = int(token)
        except ValueError:
            raise ValueError(f"Некорректное количество потоков: {token}")

        if thread_count < 1:
            raise ValueError(
                f"Количество потоков должно быть положительным: {thread_count}"
            )

        result.add(thread_count)

    if not result:
        raise ValueError("Не удалось разобрать список потоков")

    return sorted(result)


def detect_compiler(explicit=None):
    """Возвращает путь к компилятору C++ (g++ или clang++)."""
    if explicit:
        if shutil.which(explicit.split()[0]) is None:
            raise RuntimeError(f"Компилятор не найден: {explicit}")
        return explicit

    if os.environ.get("CXX") and shutil.which(os.environ["CXX"].split()[0]):
        return os.environ["CXX"]

    candidates = (
        ["clang++", "g++", "g++-14", "g++-13", "g++-12"]
        if sys.platform == "darwin"
        else ["g++", "clang++"]
    )

    for candidate in candidates:
        if shutil.which(candidate):
            return candidate

    raise RuntimeError(
        "Компилятор C++ не найден.\n"
        "  macOS:  xcode-select --install ; brew install libomp\n"
        "  Ubuntu: sudo apt install build-essential"
    )


def compiler_is_clang(compiler):
    """По имени судить нельзя: на macOS g++ — это clang."""
    try:
        result = subprocess.run(
            [*shlex.split(compiler), "--version"],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
    except OSError:
        return False

    return "clang" in result.stdout.lower()


def find_homebrew_prefix():
    """Префикс Homebrew для keg-only libomp."""
    for command in (["brew", "--prefix"],):
        if shutil.which(command[0]):
            result = subprocess.run(
                command,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if result.returncode == 0 and result.stdout.strip():
                return result.stdout.strip()

    for path in ("/opt/homebrew", "/usr/local"):
        if os.path.isdir(path):
            return path

    return ""


def detect_openmp_flags(compiler):
    """Флаги OpenMP для текущей платформы и компилятора."""
    if sys.platform == "darwin" and compiler_is_clang(compiler):
        prefix = find_homebrew_prefix()
        flags = ["-Xpreprocessor", "-fopenmp"]

        libomp = os.path.join(prefix, "opt", "libomp") if prefix else ""

        if libomp and os.path.isdir(libomp):
            flags.append(f"-I{os.path.join(libomp, 'include')}")
            flags.append(f"-L{os.path.join(libomp, 'lib')}")
        else:
            print(
                "Предупреждение: libomp не найден (brew install libomp).",
                file=sys.stderr,
            )

        flags.append("-lomp")
        return flags

    return ["-fopenmp"]


# --------------------------------------------------
# Сборка и запуск
# --------------------------------------------------

def compile_program(compiler, source, executable, optimization, openmp_flags):
    command = [
        *shlex.split(compiler),
        "-std=c++17",
        f"-{optimization}",
        *openmp_flags,
        str(source),
        "-o",
        str(executable),
    ]

    print("\nКомпиляция:")
    print(" " .join(command))

    subprocess.run(command, check=True)


def invoke(executable, mode, size, threads):
    """Один запуск программы. Возвращает вывод; ошибки — исключением."""
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = str(threads)
    env["OMP_DYNAMIC"] = "FALSE"

    result = subprocess.run(
        [str(executable), mode, str(size)],
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    output = result.stdout + result.stderr

    if result.returncode != 0:
        raise RuntimeError(
            f"Ошибка запуска: mode={mode}, size={size}, threads={threads}\n"
            f"{output.strip()}"
        )

    return output


def run_check(executable, size, threads):
    """Проверка совпадения последовательного и параллельного результата.

    Режим check не печатает TIME_SECONDS, поэтому время здесь не извлекаем.
    """
    print(f"\nПроверка корректности: размер {size}, потоков {threads}")

    output = invoke(executable, "check", size, threads)
    print(output.strip())

    if "не совпадают" in output:
        raise RuntimeError(
            f"Результаты не совпадают для размера {size} "
            f"при {threads} потоках"
        )


def measure(executable, mode, size, threads, repeats):
    """Возвращает минимальное время из нескольких запусков."""
    times = []

    for attempt in range(repeats):
        output = invoke(executable, mode, size, threads)

        match = TIME_RE.search(output)

        if not match:
            raise RuntimeError(
                "В выводе программы не найден TIME_SECONDS.\n"
                f"Получено:\n{output.strip()}"
            )

        elapsed = float(match.group(1))
        times.append(elapsed)
        print(f"  запуск {attempt + 1}/{repeats}: {elapsed:.6f} с")

    best = min(times)

    if repeats > 1:
        print(f"  минимум: {best:.6f} с")

    return best


# --------------------------------------------------
# Запись результатов
# --------------------------------------------------

def write_raw_csv(path, rows):
    """size,mode,threads,time_seconds — только числа, без текста."""
    with path.open("w", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        writer.writerow(["size", "mode", "threads", "time_seconds"])

        for row in rows:
            writer.writerow([
                row["size"],
                row["mode"],
                row["threads"],
                f"{row['time_seconds']:.8g}",
            ])


def summary_fields(threads):
    fields = ["size", "seq_time_seconds"]

    for thread_count in threads:
        fields.extend([
            f"par_{thread_count}_time_seconds",
            f"speedup_{thread_count}",
            f"efficiency_{thread_count}",
        ])

    return fields


def summary_rows(sizes, threads, seq_times, par_times):
    for size in sizes:
        seq_time = seq_times[size]
        row = {"size": size, "seq_time_seconds": f"{seq_time:.8f}"}

        for thread_count in threads:
            par_time = par_times[(size, thread_count)]
            speedup = seq_time / par_time
            efficiency = speedup / thread_count

            row[f"par_{thread_count}_time_seconds"] = f"{par_time:.8f}"
            row[f"speedup_{thread_count}"] = f"{speedup:.6f}"
            row[f"efficiency_{thread_count}"] = f"{efficiency:.6f}"

        yield row


def write_summary_csv(path, sizes, threads, seq_times, par_times):
    with path.open("w", newline="", encoding="utf-8") as file:
        writer = csv.DictWriter(file, fieldnames=summary_fields(threads))
        writer.writeheader()
        writer.writerows(summary_rows(sizes, threads, seq_times, par_times))


# --------------------------------------------------
# main
# --------------------------------------------------

def ask_thread_spec(cpu_count):
    """Интерактивно спрашивает, как задать количество потоков.

    Возвращает строку спецификации для parse_thread_spec
    либо None, если пользователь выбрал автоопределение.
    """
    default_spec = " ".join(str(t) for t in detect_default_threads(cpu_count))

    print()
    print("=" * 60)
    print("КАК ЗАДАТЬ КОЛИЧЕСТВО ПОТОКОВ?")
    print("=" * 60)
    print(f"  Обнаружено логических процессоров: {cpu_count}")
    print()
    print("  1) Автоматически (по числу ядер)")
    print(f"     -> {default_spec}")
    print("  2) Ввести вручную (например: 1, 2, 4, 8, 10)")
    print("  3) Все значения от 1 до числа ядер")
    print()

    while True:
        try:
            answer = input("Выбор [1/2/3, по умолчанию 1]: ").strip()
        except EOFError:
            print("\nВвод недоступен, используется автоматический режим.")
            return None

        if answer in ("", "1"):
            print(f"Выбрано: автоматически -> {default_spec}")
            return None

        if answer == "3":
            print(f"Выбрано: все значения 1..{cpu_count}")
            return "all"

        if answer == "2":
            try:
                raw = input(
                    "Введите количество потоков "
                    "(например '1,2,4,8,10' или '1-10'): "
                ).strip()
            except EOFError:
                print("\nВвод недоступен, используется автоматический режим.")
                return None

            if not raw:
                print("Пустой ввод, используется автоматический режим.")
                return None

            return raw

        print("Пожалуйста, введите 1, 2 или 3.")


def main():
    parser = argparse.ArgumentParser(
        description="Бенчмарк OpenMP-версии labA_07 (Linux и macOS)",
    )

    parser.add_argument(
        "--source", default="labA_07.cpp",
        help="Исходный C++ файл (по умолчанию labA_07.cpp)",
    )
    parser.add_argument(
        "--compiler", default=None,
        help="Компилятор: g++, clang++ (по умолчанию выбирается сам)",
    )
    parser.add_argument(
        "--sizes", nargs="+", type=int, default=DEFAULT_SIZES,
        help="Размеры матриц",
    )
    parser.add_argument(
        "--threads", nargs="+", default=None,
        metavar="SPEC",
        help=(
            "Количество потоков: 'auto' (по числу CPU), 'all' (1..CPU), "
            "список '1 2 4 8 10' или '1,2,4,8,10', "
            "диапазон '1-10' или '1-10:2'. "
            "Без этого флага скрипт спросит в интерактивном режиме"
        ),
    )
    parser.add_argument(
        "--no-ask", action="store_true",
        help=(
            "Не задавать вопросы: если --threads не указан, "
            "использовать автоматический режим"
        ),
    )
    parser.add_argument(
        "--optimization", choices=OPTIMIZATIONS,
        default=DEFAULT_OPTIMIZATION, help="Уровень оптимизации",
    )
    parser.add_argument(
        "--repeats", type=int, default=1,
        help="Повторов на измерение; берётся минимум (по умолчанию 1)",
    )
    parser.add_argument(
        "--output", default=None,
        help="Каталог для результатов",
    )
    parser.add_argument(
        "--report-dir", default=None,
        help=(
            "Дополнительно записать measurements.csv и summary.csv "
            "в указанный каталог (для OpenMP_Report/results)"
        ),
    )

    args = parser.parse_args()

    if any(size <= 0 for size in args.sizes):
        parser.error("Размеры матриц должны быть положительными")

    if args.repeats < 1:
        parser.error("Число повторов должно быть не меньше 1")

    cpu_count = detect_cpu_count()

    thread_spec = args.threads

    if thread_spec is None:
        if args.no_ask or not sys.stdin.isatty():
            thread_spec = None
        else:
            answer = ask_thread_spec(cpu_count)
            thread_spec = [answer] if answer else None

    try:
        threads = parse_thread_spec(thread_spec, cpu_count)
    except ValueError as error:
        parser.error(str(error))

    if not threads:
        parser.error("Не удалось определить число потоков")

    too_many = [t for t in threads if t > cpu_count]

    if too_many:
        print(
            f"Предупреждение: потоков {too_many} больше, "
            f"чем логических CPU ({cpu_count}).",
            file=sys.stderr,
        )

    source = Path(args.source).resolve()

    if not source.is_file():
        parser.error(f"Исходный файл не найден: {source}")

    compiler = detect_compiler(args.compiler)
    openmp_flags = detect_openmp_flags(compiler)

    opt_suffix = args.optimization
    output_dir = Path(
        args.output or f"benchmark_results_{opt_suffix}_{sys.platform}"
    )
    output_dir.mkdir(parents=True, exist_ok=True)

    executable = (output_dir / "labA_07").resolve()
    raw_path = output_dir / "raw_results.csv"
    summary_path = output_dir / "summary_results.csv"

    print("=" * 40)
    print("OPENMP BENCHMARK")
    print("=" * 40)
    print(f"Платформа: {sys.platform}")
    print(f"Компилятор: {compiler}")
    print(f"Флаги OpenMP: {' '.join(openmp_flags)}")
    print(f"Оптимизация: -{args.optimization}")
    print(f"Логических CPU: {cpu_count}")
    print(f"Потоки: {threads}")
    print(f"Размеры матриц: {args.sizes}")
    print(f"Повторов на измерение: {args.repeats}")
    print(f"Результаты: {output_dir.resolve()}")
    print("=" * 40)

    compile_program(
        compiler, source, executable, args.optimization, openmp_flags
    )

    raw_rows = []
    seq_times = {}
    par_times = {}

    max_threads = max(threads)

    for size in args.sizes:
        print(f"\n{'=' * 40}")
        print(f"РАЗМЕР МАТРИЦЫ: {size}x{size}")
        print(f"{'=' * 40}")

        run_check(executable, size, max_threads)

        print("\nПоследовательная версия...")
        seq_time = measure(executable, "seq", size, 1, args.repeats)
        seq_times[size] = seq_time
        raw_rows.append({
            "size": size, "mode": "seq",
            "threads": 1, "time_seconds": seq_time,
        })

        for thread_count in threads:
            print(f"\nПараллельная версия: {thread_count} потоков...")
            par_time = measure(
                executable, "par", size, thread_count, args.repeats
            )
            par_times[(size, thread_count)] = par_time
            raw_rows.append({
                "size": size, "mode": "par",
                "threads": thread_count, "time_seconds": par_time,
            })

    write_raw_csv(raw_path, raw_rows)
    write_summary_csv(summary_path, args.sizes, threads, seq_times, par_times)

    print("\nТестирование завершено.")
    print(f"Исходные результаты: {raw_path.resolve()}")
    print(f"Сводная таблица: {summary_path.resolve()}")

    if args.report_dir:
        report_dir = Path(args.report_dir)
        report_dir.mkdir(parents=True, exist_ok=True)

        measurements = report_dir / "measurements.csv"
        summary = report_dir / "summary.csv"

        shutil.copyfile(raw_path, measurements)
        shutil.copyfile(summary_path, summary)

        print(f"Для отчёта: {measurements.resolve()}")
        print(f"Для отчёта: {summary.resolve()}")


if __name__ == "__main__":
    try:
        main()
    except (subprocess.CalledProcessError, RuntimeError, OSError) as error:
        print(f"\nОШИБКА: {error}", file=sys.stderr)
        sys.exit(1)
