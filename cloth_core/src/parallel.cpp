#include "failoring/parallel.hpp"

#include <algorithm>
#include <cstdlib>

#if defined(__wasm__)

namespace fl {
struct ThreadPool::Impl {};
ThreadPool& ThreadPool::get() { static ThreadPool p; return p; }
ThreadPool::ThreadPool() : d_(nullptr) {}
ThreadPool::~ThreadPool() {}
int ThreadPool::threads() const { return 1; }
void ThreadPool::setThreads(int) {}
int ThreadPool::automaticThreads() { return 1; }
void ThreadPool::runOnAll(const std::function<void(int)>& fn) { fn(0); }
void ThreadPool::parallelFor(int n, int, const std::function<void(int, int)>& fn) { if (n > 0) fn(0, n); }
}  // namespace fl

#else

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <vector>
#if defined(__APPLE__)
#include <sys/sysctl.h>
#endif

namespace fl {

namespace {
thread_local bool tInside = false;  // a task that asks for more parallelism runs it on its own thread
inline void cpuRelax() {
#if defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_pause();
#elif defined(__aarch64__)
    __asm__ __volatile__("yield");
#endif
}
}  // namespace

// A region is open from the moment it is posted until the caller has run out of work itself. A worker joins only while it is
// open, and the caller waits only for workers that joined: one that the system has not woken yet, or has put aside for some
// other thread (the body bake runs beside the solver), holds nobody up.
struct ThreadPool::Impl {
    std::vector<std::thread> th;
    std::mutex m, run;             // run: one parallel region at a time (two solvers may share the pool)
    std::condition_variable cv;
    std::atomic<unsigned> gen{0};
    std::atomic<int> inside{0};
    bool open = false;             // under m
    std::atomic<bool> stop{false};
    const std::function<void(int)>* job = nullptr;
    int n = 1;
    int spin = 2000;

    void loop(int id, unsigned seen) {
        tInside = true;
        for (;;) {
            // regions come in quick succession: watch for a new one for some microseconds before going to sleep
            for (int k = 0; k < spin && gen.load(std::memory_order_acquire) == seen && !stop.load(std::memory_order_relaxed); ++k) cpuRelax();
            const std::function<void(int)>* f = nullptr;
            {
                std::unique_lock<std::mutex> l(m);
                cv.wait(l, [&] { return stop.load() || gen.load() != seen; });
                if (stop.load()) return;
                seen = gen.load();
                if (open) { f = job; inside.fetch_add(1, std::memory_order_relaxed); }
            }
            if (!f) continue;
            (*f)(id);
            inside.fetch_sub(1, std::memory_order_acq_rel);
        }
    }
    void start(int count) {
        n = std::max(1, count);
        stop = false;
        spin = std::thread::hardware_concurrency() >= 4 ? 2000 : 100;   // few cores: leave them to whoever has work
        const unsigned g = gen.load();
        for (int i = 1; i < n; ++i) th.emplace_back([this, i, g] { loop(i, g); });
    }
    void finish() {
        { std::lock_guard<std::mutex> l(m); stop = true; }
        cv.notify_all();
        for (auto& t : th) t.join();
        th.clear();
    }
};

int ThreadPool::automaticThreads() {
    if (const char* e = std::getenv("FL_THREADS")) return std::max(1, std::min(64, std::atoi(e)));
#if defined(__APPLE__)
    int p = 0;
    size_t len = sizeof(p);
    // the performance cores only: an efficiency core holding a task that others wait for slows the whole solve down
    if (sysctlbyname("hw.perflevel0.physicalcpu", &p, &len, nullptr, 0) == 0 && p > 0) return std::min(p, 8);
#endif
    const int hc = static_cast<int>(std::thread::hardware_concurrency());
    return hc <= 2 ? std::max(1, hc) : std::min(8, std::max(2, hc / 2));
}

ThreadPool& ThreadPool::get() { static ThreadPool p; return p; }
ThreadPool::ThreadPool() : d_(new Impl) { d_->start(automaticThreads()); }
ThreadPool::~ThreadPool() { d_->finish(); delete d_; }
int ThreadPool::threads() const { return d_->n; }
void ThreadPool::setThreads(int n) {
    if (n <= 0) n = automaticThreads();
    std::lock_guard<std::mutex> r(d_->run);
    if (n == d_->n) return;
    d_->finish();
    d_->start(n);
}

void ThreadPool::runOnAll(const std::function<void(int)>& fn) {
    if (tInside || d_->n <= 1) { fn(0); return; }
    std::lock_guard<std::mutex> r(d_->run);
    {
        std::lock_guard<std::mutex> l(d_->m);
        d_->job = &fn;
        d_->open = true;
        d_->gen.fetch_add(1, std::memory_order_acq_rel);
    }
    d_->cv.notify_all();
    tInside = true;
    fn(0);
    tInside = false;
    { std::lock_guard<std::mutex> l(d_->m); d_->open = false; }
    for (int k = 0; d_->inside.load(std::memory_order_acquire) > 0; ++k) {
        if (k < 4000) cpuRelax();
        else std::this_thread::yield();
    }
}

void ThreadPool::parallelFor(int n, int grain, const std::function<void(int, int)>& fn) {
    if (n <= 0) return;
    grain = std::max(1, grain);
    if (tInside || d_->n <= 1 || n <= grain) {
        for (int b = 0; b < n; b += grain) fn(b, std::min(n, b + grain));
        return;
    }
    std::atomic<int> next{0};
    runOnAll([&](int) {
        for (;;) {
            const int b = next.fetch_add(grain, std::memory_order_relaxed);
            if (b >= n) return;
            fn(b, std::min(n, b + grain));
        }
    });
}

}  // namespace fl

#endif
