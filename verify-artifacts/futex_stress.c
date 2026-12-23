/* 旧版红球=end-of-stream 测试缺陷（waker 提前耗尽），f0=f1=400000 签名排除内核因素。
 * T1-v2 正式版：按 fsfix 语义修正（waker 循环 !waiter_done && !stop，迭代预算充足）。
 * futex T1-v2 修复版(fix): waker 不再提前退场
 * 原版缺陷：2 个 waker 各 200000 次 increment 后退场（fword 终值=400000=2*ROUNDS），
 * 慢速 waiter 追到 ~60% 时读到终值 400000 再 FUTEX_WAIT 必然无人可唤醒 → 2s ETIMEDOUT，
 * 这是测试结构性缺陷（end-of-stream 阻塞），不是内核丢唤醒。
 * 修复：waker/waiter_cancel 持续跑到 waiter 完成（waiter_done）为止。
 * 保留 diag 判别：WAIT_TIMEOUT 行输出 waker_delta（此时 waker 仍在跑），
 *   waker_delta>0 且超时 = 真丢唤醒（内核回归信号）；
 *   waker_delta==0 且超时 = waker 已达安全上限，视为异常。
 * 参数与原版一致：ROUNDS 200000 / waiter 2s / cancel 1us / waker x2。
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <errno.h>

#ifndef FUTEX_WAIT
#define FUTEX_WAIT 0
#define FUTEX_WAKE 1
#endif
#ifndef SYS_futex
#define SYS_futex 202
#endif

static volatile int fword = 0;
static volatile long waiter_progress = 0;
static volatile long waker_progress = 0;
static volatile int stop = 0;
static volatile int waiter_done = 0;
#define ROUNDS 200000

static int futex(volatile int *uaddr, int futex_op, int val,
                 const struct timespec *timeout) {
    return syscall(SYS_futex, uaddr, futex_op, val, timeout, NULL, 0);
}

static void *waiter(void *arg) {
    for (long i = 0; i < ROUNDS && !stop; i++) {
        int v = fword;
        if (__sync_bool_compare_and_swap(&fword, v, v)) {
            long w0 = waker_progress;
            int f0 = fword;
            struct timespec ts;
            ts.tv_sec = 2; ts.tv_nsec = 0;
            int r = futex(&fword, FUTEX_WAIT, v, &ts);
            if (r == -1 && errno == ETIMEDOUT) {
                fprintf(stderr, "WAIT_TIMEOUT i=%ld waker_delta=%ld f0=%d f1=%d\n",
                        i, waker_progress - w0, f0, fword);
                stop = 1;
                waiter_done = 1;
                return (void *)1;
            }
        }
        waiter_progress++;
        if (i % 50000 == 0 && i > 0)
            fprintf(stderr, "PROGRESS i=%ld waiter=%ld waker=%ld\n",
                    i, waiter_progress, waker_progress);
    }
    waiter_done = 1;
    return NULL;
}

static void *waiter_cancel(void *arg) {
    for (long i = 0; i < ROUNDS && !stop && !waiter_done; i++) {
        int v = fword;
        struct timespec ts;
        ts.tv_sec = 0; ts.tv_nsec = 1000;
        futex(&fword, FUTEX_WAIT, v, &ts);
    }
    return NULL;
}

static void *waker(void *arg) {
    for (long i = 0; !waiter_done && !stop; i++) {
        __sync_fetch_and_add(&fword, 1);
        futex(&fword, FUTEX_WAKE, 2, NULL);
        waker_progress++;
        if (i >= 40000000) break; /* 安全上限，防 waiter 死锁时 waker 空转溢出 */
    }
    return NULL;
}

int main(int argc, char **argv) {
    int n = argc > 1 ? atoi(argv[1]) : 3;
    for (int round = 1; round <= n; round++) {
        stop = 0; waiter_progress = 0; waker_progress = 0; fword = 0;
        waiter_done = 0;
        pthread_t t1, t2, t3, t4;
        pthread_create(&t1, 0, waiter, 0);
        pthread_create(&t2, 0, waiter_cancel, 0);
        pthread_create(&t3, 0, waker, 0);
        pthread_create(&t4, 0, waker, 0);
        pthread_join(t1, NULL); pthread_join(t2, NULL);
        pthread_join(t3, NULL); pthread_join(t4, NULL);
        if (stop) { printf("futex_stress round=%d RESULT=FAIL\n", round); return 1; }
        printf("futex_stress round=%d waiter=%ld waker=%ld RESULT=PASS\n",
               round, waiter_progress, waker_progress);
    }
    printf("futex_stress ALL_%d_ROUNDS_PASS\n", n);
    return 0;
}
