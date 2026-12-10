/* Diagnostic only, not part of any package (remove before merge).
 *
 * LD_PRELOAD this into a process to print a native backtrace when the process dies
 * with SIGTRAP, SIGILL, SIGABRT, SIGSEGV or SIGBUS. Each frame is printed as the
 * module, the offset inside that module, and the nearest exported symbol with its
 * offset. The reuse workflow builds it with the NDK for x86_64 Android (API 35); the
 * device script pushes it beside itself and runs node with LD_PRELOAD set.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/ucontext.h>
#include <unistd.h>

/* Reads a 32-bit word at a fixed offset from the thread pointer (%fs). The window
 * below lies inside the executable's static TLS block, where node keeps the V8
 * per-thread assert state (the only initialized TLS object: .tdata is 4 bytes). */
static unsigned int read_fs_u32(long off) {
	unsigned int v;
	__asm__ volatile("movl %%fs:(%1), %0" : "=r"(v) : "r"(off) : "memory");
	return v;
}

static void dump_window(const char *tag) {
	long off;
	fprintf(stderr, "ferrux-diag: tls %s:", tag);
	for (off = -0x1c0; off <= -0x1a0; off += 4)
		fprintf(stderr, " [%ld]=%08x", off, read_fs_u32(off));
	fprintf(stderr, "\n");
}

static void report(int sig, siginfo_t *info, void *uctx) {
	void *frames[128];
	int n = backtrace(frames, 128);

	dump_window("at-abort");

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

	dump_window("at-start");
	memset(&sa, 0, sizeof sa);
	sa.sa_sigaction = report;
	sa.sa_flags = SA_SIGINFO;
	sigemptyset(&sa.sa_mask);
	for (i = 0; i < sizeof sigs / sizeof sigs[0]; i++)
		sigaction(sigs[i], &sa, NULL);
}
