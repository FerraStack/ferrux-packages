/* Diagnostic only, not part of any package (remove before merge).
 *
 * LD_PRELOAD this into a process to print the static TLS area (nonzero words) and a
 * native backtrace when the process dies with SIGTRAP, SIGILL, SIGABRT, SIGSEGV or
 * SIGBUS. Each frame is printed as the module, the offset inside that module, and the
 * nearest exported symbol with its offset. The reuse workflow builds it with the NDK
 * for x86_64 Android (API 35); the device script pushes it beside itself and runs node
 * with LD_PRELOAD set.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/ucontext.h>
#include <unistd.h>

static int pfd[2] = {-1, -1};

/* Reads 32 bits at addr without faulting: a pipe write returns EFAULT for an
 * unmapped address instead of crashing the process. */
static int safe_read32(const void *addr, unsigned int *out) {
	unsigned char buf[4];

	if (pfd[0] < 0 || write(pfd[1], addr, 4) != 4)
		return 0;
	if (read(pfd[0], buf, 4) != 4)
		return 0;
	memcpy(out, buf, 4);
	return 1;
}

/* Prints the nonzero 32-bit words of the static TLS area below the thread pointer
 * (%fs:0 is the TCB self pointer). The V8 per-thread assert word is the only
 * initialized TLS object in node (.tdata is 4 bytes, value 0xffffffdf). */
static void dump_tls(const char *tag) {
	unsigned long tp;
	long off;
	unsigned int v;

	__asm__ volatile("movq %%fs:0, %0" : "=r"(tp));
	fprintf(stderr, "ferrux-diag: tls %s tp=%lx:", tag, tp);
	for (off = -0x400; off <= -0x8; off += 4) {
		if (safe_read32((const void *)(tp + off), &v) && v != 0)
			fprintf(stderr, " [%ld]=%08x", off, v);
	}
	fprintf(stderr, "\n");
}

static void report(int sig, siginfo_t *info, void *uctx) {
	void *frames[128];
	int n = backtrace(frames, 128);

	dump_tls("at-abort");
	fprintf(stderr, "ferrux-diag: signal %d code %d addr %p\n", sig,
		info ? info->si_code : -1, info ? info->si_addr : NULL);
#if defined(__x86_64__)
	if (uctx) {
		ucontext_t *uc = (ucontext_t *)uctx;
		fprintf(stderr, "ferrux-diag: rip %p\n",
			(void *)uc->uc_mcontext.gregs[REG_RIP]);
	}
#endif
	for (int i = 0; i < n; i++) {
		Dl_info di;
		memset(&di, 0, sizeof di);
		if (dladdr(frames[i], &di) && di.dli_fname) {
			unsigned long off =
				(unsigned long)((char *)frames[i] - (char *)di.dli_fbase);
			if (di.dli_sname) {
				unsigned long soff = (unsigned long)((char *)frames[i] -
								     (char *)di.dli_saddr);
				fprintf(stderr, "ferrux-diag: #%02d %s+0x%lx %s+0x%lx\n", i,
					di.dli_fname, off, di.dli_sname, soff);
			} else {
				fprintf(stderr, "ferrux-diag: #%02d %s+0x%lx ?\n", i,
					di.dli_fname, off);
			}
		} else {
			fprintf(stderr, "ferrux-diag: #%02d %p ?\n", i, frames[i]);
		}
	}
	fflush(stderr);
	signal(sig, SIG_DFL);
	raise(sig);
}

__attribute__((constructor)) static void install(void) {
	static const int sigs[] = {SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS};
	struct sigaction sa;
	size_t i;

	if (pipe(pfd) != 0)
		pfd[0] = pfd[1] = -1;
	dump_tls("at-start");
	memset(&sa, 0, sizeof sa);
	sa.sa_sigaction = report;
	sa.sa_flags = SA_SIGINFO;
	sigemptyset(&sa.sa_mask);
	for (i = 0; i < sizeof sigs / sizeof sigs[0]; i++)
		sigaction(sigs[i], &sa, NULL);
}
