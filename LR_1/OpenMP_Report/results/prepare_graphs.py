import csv
from pathlib import Path

RESULTS_DIR = Path(__file__).parent

MEASUREMENTS_FILE = RESULTS_DIR / "measurements.csv"
SUMMARY_FILE = RESULTS_DIR / "summary.csv"

# Число физических ядер целевой машины. При p > 4 возникает переподписка,
# поэтому такие измерения не используются для оценки доли параллельной
# части в модели Амдала, но остаются на графиках как отдельные точки.
PHYSICAL_CORES = 4


def amdahl_speedup(threads, p_fraction):
    """Ускорение по закону Амдала для заданной доли параллельной части."""
    return 1.0 / ((1.0 - p_fraction) + p_fraction / threads)


def estimate_parallel_fraction(points):
    """Оценка доли параллельной части P методом наименьших квадратов.

    points -- список пар (число потоков, измеренное ускорение).
    Минимизируется сумма квадратов отклонений измеренного ускорения
    от модели Амдала по всем доступным значениям p.
    """
    def squared_error(p_fraction):
        return sum(
            (measured - amdahl_speedup(threads, p_fraction)) ** 2
            for threads, measured in points
        )

    # Грубый поиск на [0, 1], затем уточнение вблизи найденного минимума.
    best = min((i / 10000 for i in range(10001)), key=squared_error)
    low = max(0.0, best - 0.0001)
    high = min(1.0, best + 0.0001)
    refined = [low + (high - low) * i / 1000 for i in range(1001)]
    return min(refined, key=squared_error)


# Читаем исходные замеры
with MEASUREMENTS_FILE.open(newline="") as file:
    measurements = list(csv.DictReader(file))

# Читаем таблицу с ускорением и эффективностью
with SUMMARY_FILE.open(newline="") as file:
    summaries = list(csv.DictReader(file))

# Проверяем размеры матриц
sizes = sorted({int(row["size"]) for row in measurements})

for size in sizes:
    # Последовательное время
    seq_rows = [
        row for row in measurements
        if int(row["size"]) == size and row["mode"] == "seq"
    ]

    if len(seq_rows) != 1:
        raise ValueError(
            f"Для размера {size} ожидалась одна "
            "строка последовательного измерения"
        )

    seq_time = float(seq_rows[0]["time_seconds"])

    # Параллельные измерения
    parallel = {
        int(row["threads"]): float(row["time_seconds"])
        for row in measurements
        if int(row["size"]) == size and row["mode"] == "par"
    }

    summary_rows = [
        row for row in summaries
        if int(row["size"]) == size
    ]

    if len(summary_rows) != 1:
        raise ValueError(
            f"Для размера {size} ожидалась одна "
            "строка в summary.csv"
        )

    summary = summary_rows[0]

    # Оценка доли параллельной части методом наименьших квадратов.
    # В подгонку включаются только значения p, не превышающие число
    # физических ядер: при p > 4 режим переподписки не описывается
    # законом Амдала и исказил бы оценку P.
    measured_points = [
        (threads, seq_time / par_time)
        for threads, par_time in parallel.items()
        if threads <= PHYSICAL_CORES
    ]
    p_fraction = estimate_parallel_fraction(measured_points)

    output_file = RESULTS_DIR / f"plot_{size}.csv"

    with output_file.open("w", newline="") as file:
        writer = csv.writer(file)

        writer.writerow([
            "threads",
            "seq_time",
            "par_time",
            "speedup",
            "efficiency",
            "amdahl"
        ])

        for threads, par_time in sorted(parallel.items()):
            # Берём ускорение и эффективность из summary.csv
            speedup = float(summary[f"speedup_{threads}"])
            efficiency = float(summary[f"efficiency_{threads}"])

            writer.writerow([
                threads,
                seq_time,
                par_time,
                speedup,
                efficiency,
                amdahl_speedup(threads, p_fraction)
            ])

    print(f"Создан {output_file.name} (P={p_fraction:.4f})")

print("Подготовка данных для графиков завершена.")
