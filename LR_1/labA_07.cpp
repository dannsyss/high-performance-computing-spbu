#include <iostream>
#include <cstdlib>
#include <cstdio>
#include <ctime>
#include <chrono> // Библиотека для замера времени выполнения
#include <cmath>
#include <string>

double **init_matrix(int n)
{
    double **matrix = new double *[n];

    for (int i = 0; i < n; i++)
    {
        matrix[i] = new double[n](); // Добавил зануление матрицы при создании, чтобы избежать неопределенного поведения
    }

    return matrix;
}

// Добавил функцию для освобождения памяти
void free_matrix(double **m, int n)
{
    if (!m) return;

    for (int i = 0; i < n; i++)
    {
        delete[] m[i]; // Сначала удаляем строки
    }

    delete[] m; // Затем удаляем массив указателей
}

double **ones(int n)
{
    double **ones = init_matrix(n);

    for (int i = 0; i < n; i++)
    {
        for (int j = 0; j < n; j++)
        {
            ones[i][j] = 1;
        }
    }

    return ones;
}

void set_values(double **a, double fMin, double fMax, int n) // Исправил тип возвращаемого значения на void
{
    for (int i = 0; i < n; i++)
    {
        for (int j = 0; j < n; j++)
        {
            double f = (double)rand() / RAND_MAX;
            a[i][j] = fMin + f * (fMax - fMin);
        }
    }
}

double **matmul_par(double **a, double **b, int n)
{
    double **res = init_matrix(n);

    #pragma omp parallel for schedule(static)
    for (int i = 0; i < n; ++i)
    {
        for (int j = 0; j < n; ++j)
        {
            for (int k = 0; k < n; ++k)
            {
                res[i][j] += a[i][k] * b[k][j];
            }
        }
    }

    return res;
}

double **matmul_seq(double **a, double **b, int n)
{
    double **res = init_matrix(n);

    for (int i = 0; i < n; ++i)
    {
        for (int j = 0; j < n; ++j)
        {
            for (int k = 0; k < n; ++k)
            {
                res[i][j] += a[i][k] * b[k][j];
            }
        }
    }

    return res;
}

double **matcube_par(double **a, int n)
{
    double **sqr = matmul_par(a, a, n); // Выделили память под промежуточную матрицу, использовали и забыли

    double **res = matmul_par(a, sqr, n);

    free_matrix(sqr, n); // Добавил освобождение памяти промежуточной матрицы

    return res;
}

double **matcube_seq(double **a, int n)
{
    double **sqr = matmul_seq(a, a, n);

    double **res = matmul_seq(a, sqr, n);

    free_matrix(sqr, n);

    return res;
}

double **matsquare_and_mul_par(double **a, double **b, int n)
{
    double **sqr = matmul_par(a, a, n);

    double **res = matmul_par(sqr, b, n);

    free_matrix(sqr, n);

    return res;
}

double **matsquare_and_mul_seq(double **a, double **b, int n)
{
    double **sqr = matmul_seq(a, a, n);

    double **res = matmul_seq(sqr, b, n);

    free_matrix(sqr, n);

    return res;
}

double **sum_all_par(double **a, double **b, double **c, int n)
{
    double **result = init_matrix(n);

    #pragma omp parallel for schedule(static)
    for (int i = 0; i < n; i++)
    {
        for (int j = 0; j < n; j++)
        {
            result[i][j] = a[i][j] + b[i][j] + c[i][j];
        }
    }

    return result;
}

double **sum_all_seq(double **a, double **b, double **c, int n)
{
    double **result = init_matrix(n);

    for (int i = 0; i < n; i++)
    {
        for (int j = 0; j < n; j++)
        {
            result[i][j] = a[i][j] + b[i][j] + c[i][j];
        }
    }

    return result;
}

void printm(double **m, int n)
{
    for (int i = 0; i < n; i++)
    {
        for (int j = 0; j < n; j++)
        {
            std::printf("%.3f ", m[i][j]);
        }
        std::printf("\n");
    }
}

// Добавил функцию для сравнения матриц с учетом погрешности
bool compare_matrices(double **a, double **b, int n)
{
    for (int i = 0; i < n; ++i)
    {
        for (int j = 0; j < n; ++j)
        {
            if (std::fabs(a[i][j] - b[i][j]) > 1e-6) // Используем fabs для сравнения с плавающей точкой
            {
                return false;
            }
        }
    }

    return true;
}

int main(int argc, char* argv[])
{
    if (argc != 3)
    {
        std::cerr << "Использование: ./labA_07 <seq|par|check> <размер матрицы>\n";
        return 1;
    }

    std::string mode = argv[1];
    int n;

    try
    {
        std::size_t pos = 0;
        n = std::stoi(argv[2], &pos);

        if (pos != std::string(argv[2]).size())
        {
            throw std::invalid_argument("Invalid matrix size");
        }
    }
    catch (const std::exception&)
    {
        std::cerr << "Размер матрицы должен быть целым числом.\n";
        return 1;
    }

    if (mode != "seq" && mode != "par" && mode != "check")
    {
        std::cout << "Неизвестный режим. Используйте 'seq', 'par' или 'check'.\n";
        return 1;
    }

    if (n <= 0)
    {
        std::cerr << "Размер матрицы должен быть положительным\n";
        return 1;
    }

    bool check_ok = true;

    srand(42); // Фиксируем значение генератора случайных чисел для воспроизводимости

    int fMin = 1;
    int fMax = 10;

    double **B = init_matrix(n);
    set_values(B, fMin, fMax, n);

    double **C = init_matrix(n);
    set_values(C, fMin, fMax, n); // Исправил заполнение матрицы C (C вместо B в set_values())

    double **D = init_matrix(n);
    set_values(D, fMin, fMax, n); // Исправил заполнение матрицы D (D вместо B в set_values())

    double **E = ones(n);

    if (mode == "seq")
    {
        auto start_seq = std::chrono::steady_clock::now(); // Получаем временную отметку начала вычислений

        double **B3_seq = matcube_seq(B, n);
        double **C2E_seq = matsquare_and_mul_seq(C, E, n);
        double **BD_seq = matmul_seq(B, D, n);

        double **result_seq = sum_all_seq(B3_seq, C2E_seq, BD_seq, n);

        auto end_seq = std::chrono::steady_clock::now(); // Получаем временную отметку конца вычислений

        std::chrono::duration<double> duration_seq = end_seq - start_seq; // Вычисляем разницу

        std::cout << "Время выполнения последовательного умножения матриц: " << duration_seq.count() << " секунд при размере матриц " << n << " x " << n << "\n";

        std::cout << "TIME_SECONDS=" << duration_seq.count() << "\n";

        free_matrix(result_seq, n);
        free_matrix(BD_seq, n);
        free_matrix(C2E_seq, n);
        free_matrix(B3_seq, n);
    }

    else if (mode == "par")
    {
        auto start_par = std::chrono::steady_clock::now(); // Получаем временную отметку начала вычислений

        double **B3_par = matcube_par(B, n);
        double **C2E_par = matsquare_and_mul_par(C, E, n);
        double **BD_par = matmul_par(B, D, n);

        double **result_par = sum_all_par(B3_par, C2E_par, BD_par, n);

        auto end_par = std::chrono::steady_clock::now(); // Получаем временную отметку конца вычислений

        std::chrono::duration<double> duration_par = end_par - start_par; // Вычисляем разницу
        std::cout << "Время выполнения параллельного умножения матриц: " << duration_par.count() << " секунд при размере матриц " << n << " x " << n << "\n";

        std::cout << "TIME_SECONDS=" << duration_par.count() << "\n";

        free_matrix(result_par, n);
        free_matrix(BD_par, n);
        free_matrix(C2E_par, n);
        free_matrix(B3_par, n);
    }

    else if (mode == "check")
    {
        double **B3_seq = matcube_seq(B, n);
        double **C2E_seq = matsquare_and_mul_seq(C, E, n);
        double **BD_seq = matmul_seq(B, D, n);

        double **result_seq = sum_all_seq(B3_seq, C2E_seq, BD_seq, n);

        double **B3_par = matcube_par(B, n);
        double **C2E_par = matsquare_and_mul_par(C, E, n);
        double **BD_par = matmul_par(B, D, n);

        double **result_par = sum_all_par(B3_par, C2E_par, BD_par, n);

        check_ok = compare_matrices(result_seq, result_par, n);

        if (check_ok)
        {
            std::cout << "Результаты совпадают.\n";
        }
        else
        {
            std::cout << "Результаты не совпадают!\n";
        }

        free_matrix(result_seq, n);
        free_matrix(BD_seq, n);
        free_matrix(C2E_seq, n);
        free_matrix(B3_seq, n);

        free_matrix(result_par, n);
        free_matrix(BD_par, n);
        free_matrix(C2E_par, n);
        free_matrix(B3_par, n);
    }

    // printm(result, n); // Вывод результата

    // Освобождаем все, что живет до конца main
    free_matrix(E, n);
    free_matrix(D, n);
    free_matrix(C, n);
    free_matrix(B, n);

    return (mode == "check" && !check_ok) ? 1 : 0; // Возвращаем 1, если режим проверки и результаты не совпадают
}

