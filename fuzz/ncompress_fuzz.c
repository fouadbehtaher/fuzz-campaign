/* libFuzzer harness for ncompress: calls the decoder directly instead of
 * running the CLI, so the dictionary rebuild and the block loop are what gets
 * covered. The attacker sends the compressed stream, so only the decode side
 * is driven here.
 *
 * compress.c is a single translation unit with a main(); it is included with
 * main renamed, and its own diagnostics are compiled out so a log full of
 * "corrupt input" cannot bury an ASan report. exit() is caught and turned into
 * a longjmp so an error path inside the decoder cannot kill the fuzzer. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <setjmp.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/syscall.h>

static jmp_buf nc_jb;
static int nc_jb_armed = 0;

static void nc_exit_hook(int code)
{
	(void)code;
	if (nc_jb_armed)
		longjmp(nc_jb, 1);
	_exit(1);
}

#define fprintf(...) ((int)0)
#define exit(code) nc_exit_hook(code)
#define main ncompress_main
#include "compress.c"
#undef main
#undef exit
#undef fprintf

static int nc_memfd(const char *name)
{
#ifdef SYS_memfd_create
	int fd = (int)syscall(SYS_memfd_create, name, 0);
	if (fd >= 0)
		return fd;
#endif
	char tmpl[] = "/tmp/ncfuzzXXXXXX";
	int fd2 = mkstemp(tmpl);
	if (fd2 >= 0)
		unlink(tmpl);
	return fd2;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	static int devnull = -1;
	int fd;

	if (devnull < 0)
		devnull = open("/dev/null", O_WRONLY);

	/* The decoder rejects anything without the LZW magic, and so do we: a
	 * corpus of non-streams would measure the rejection path, not the codec. */
	if (size < 4 || size > (1u << 20))
		return 0;
	if ((uint8_t)data[0] != (uint8_t)MAGIC_1 || (uint8_t)data[1] != (uint8_t)MAGIC_2)
		return 0;
	if ((data[2] & BIT_MASK) > BITS)
		return 0;

	fd = nc_memfd("ncfuzz");
	if (fd < 0)
		return 0;
	if (write(fd, data, size) != (ssize_t)size) {
		close(fd);
		return 0;
	}
	if (lseek(fd, 0, SEEK_SET) != 0) {
		close(fd);
		return 0;
	}

	if (setjmp(nc_jb) == 0) {
		nc_jb_armed = 1;
		decompress(fd, devnull);
		nc_jb_armed = 0;
	} else {
		nc_jb_armed = 0;
	}

	close(fd);
	return 0;
}

#ifdef NC_STANDALONE
#include <stdio.h>
int main(int argc, char **argv)
{
	unsigned char buf[1 << 20];
	size_t n;
	FILE *f;
	if (argc < 2) {
		fprintf(stderr, "usage: %s <file.Z>\n", argv[0]);
		return 2;
	}
	f = fopen(argv[1], "rb");
	if (!f) {
		perror("open");
		return 2;
	}
	n = fread(buf, 1, sizeof(buf), f);
	fclose(f);
	LLVMFuzzerTestOneInput(buf, n);
	return 0;
}
#endif
