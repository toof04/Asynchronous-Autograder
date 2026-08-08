#include <iostream>
int main() {
    long long sum = 0;
    for (long long i = 0; i < 200000000LL; ++i) sum += i;
    std::cout << "Hello, autograder!" << std::endl;
    return 0;
}
