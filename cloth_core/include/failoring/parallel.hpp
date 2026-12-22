#pragma once
// A small persistent thread pool for the solver's hot loops. Everything built on it gives the same bits for any thread
// count: work is split so that each output value is computed by one task, in a fixed order of operations.
//   parallelFor(n, grain, fn)   fn(begin, end) over [0, n); chunk borders depend on n and grain only, not on the threads
//   runOnAll(fn)                fn(worker) on the caller (worker 0) and on every other worker that is free to join in before
//                               the caller is done; returns when all of them are. fn(0) alone must be able to finish the work.
// WebAssembly has no threads here: everything runs on the caller.
#include <functional>

namespace fl {

class ThreadPool {
public:
    static ThreadPool& get();
    int threads() const;                 // workers including the caller (>= 1)
    void setThreads(int n);              // 0 = automatic (the performance cores); 1 = serial. Not while work runs.
    static int automaticThreads();
    void runOnAll(const std::function<void(int)>& fn);
    void parallelFor(int n, int grain, const std::function<void(int, int)>& fn);

private:
    ThreadPool();
    ~ThreadPool();
    ThreadPool(const ThreadPool&) = delete;
    struct Impl;
    Impl* d_;
};

}  // namespace fl
