/* Freestanding user-space init/shell for Katana.
 *
 * Syscall ABI (src/usermode.nim): rax number, rdi/rsi/rdx args, int $0x80.
 * Keeps its own tiny string/input helpers because no libc is linked.
 */

#ifdef __cplusplus
extern "C" {
#endif

typedef unsigned long u64;
typedef long i64;
typedef unsigned int u32;
typedef unsigned char u8;

#define SYS_WRITE     1
#define SYS_EXIT      2
#define SYS_WAIT      4
#define SYS_SPAWN     5
#define SYS_OPEN      6
#define SYS_READ      7
#define SYS_CLOSE     8
#define SYS_STAT      9
#define SYS_GETDENTS 10
#define SYS_CHDIR    11
#define SYS_GETCWD   12
#define SYS_FWRITE   13
#define SYS_SEEK     14
#define SYS_MKDIR    15
#define SYS_UNLINK   16
#define SYS_EXEC     17
#define SYS_FORK     18
#define SYS_DUP      19
#define SYS_DUP2     20

#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 4
#define O_TRUNC 8

#define ENOENT 2
#define EBADF  9
#define EFAULT 14
#define ENOTDIR 20
#define EISDIR 21
#define EINVAL 22
#define EMFILE 24
#define ENAMETOOLONG 36
#define EEXIST 17
#define EFBIG 27
#define ENOSPC 28
#define EROFS 30

#define MAX_LINE 120
#define MAX_ARGS 8
#define DIRENT_SIZE 64
#define DIRENT_BATCH 16

static i64 syscall3(u64 number, u64 a, u64 b, u64 c) {
    i64 ret;
    __asm__ volatile ("int $0x80"
        : "=a"(ret)
        : "a"(number), "D"(a), "S"(b), "d"(c)
        : "rcx", "r11", "memory");
    return ret;
}

static i64 sys_write(const char *buf, u64 len) {
    return syscall3(SYS_WRITE, (u64)buf, len, 0);
}

static u64 cstrlen(const char *s) {
    u64 n = 0;
    while (s[n] != '\0') n++;
    return n;
}

static void write_str(const char *s) {
    sys_write(s, cstrlen(s));
}

static void write_char(char ch) {
    sys_write(&ch, 1);
}

static void write_u64(u64 value) {
    char digits[24];
    int n = 0;
    if (value == 0) {
        write_char('0');
        return;
    }
    while (value > 0) {
        digits[n++] = (char)('0' + (value % 10));
        value /= 10;
    }
    while (n > 0) write_char(digits[--n]);
}

static int str_eq(const char *a, const char *b) {
    while (*a != '\0' && *b != '\0') {
        if (*a != *b) return 0;
        a++;
        b++;
    }
    return *a == *b;
}

static void write_errno(i64 err) {
    if (err < 0) err = -err;
    write_str(" (errno ");
    write_u64((u64)err);
    write_str(")");
}

static const char *errno_text(i64 err) {
    if (err < 0) err = -err;
    switch (err) {
        case ENOENT: return "no such file or directory";
        case EBADF: return "bad file descriptor";
        case EFAULT: return "bad user pointer";
        case ENOTDIR: return "not a directory";
        case EISDIR: return "is a directory";
        case EINVAL: return "invalid argument";
        case EMFILE: return "too many open files";
        case ENAMETOOLONG: return "name too long";
        case EEXIST: return "file exists";
        case EFBIG: return "file too large";
        case ENOSPC: return "no space left on device";
        case EROFS: return "read-only file system";
        default: return "error";
    }
}

static void print_error(const char *cmd, const char *arg, i64 err) {
    write_str(cmd);
    write_str(": ");
    write_str(errno_text(err));
    if (arg != 0) {
        write_str(": ");
        write_str(arg);
    }
    write_errno(err);
    write_str("\n");
}

/* Compiler helper shims: the fixture links without a libc or compiler-rt. */
void *memset(void *dst, int value, u64 len) {
    u8 *p = (u8 *)dst;
    for (u64 i = 0; i < len; i++) p[i] = (u8)value;
    return dst;
}

void *memcpy(void *dst, const void *src, u64 len) {
    u8 *d = (u8 *)dst;
    const u8 *s = (const u8 *)src;
    for (u64 i = 0; i < len; i++) d[i] = s[i];
    return dst;
}

static char getcwd_buf[64];

static void print_prompt(void) {
    i64 n = syscall3(SYS_GETCWD, (u64)getcwd_buf, sizeof(getcwd_buf), 0);
    write_str("katana:");
    if (n < 0) {
        write_str("?");
    } else {
        write_str(getcwd_buf);
    }
    write_str("> ");
}

static int read_line(char *line, int max_len) {
    int len = 0;
    for (;;) {
        char ch = 0;
        i64 n = syscall3(SYS_READ, 0, (u64)&ch, 1);
        if (n <= 0) {
            line[len] = '\0';
            return len;
        }
        if (ch == '\r' || ch == '\n') {
            write_str("\n");
            line[len] = '\0';
            return len;
        }
        if (ch == '\b' || ch == 127) {
            if (len > 0) {
                len--;
                write_str("\b \b");
            }
            continue;
        }
        if (ch >= 32 && ch < 127 && len < max_len - 1) {
            line[len++] = ch;
            write_char(ch);
        }
    }
}

static int tokenize(char *line, char **argv, int max_args) {
    int argc = 0;
    char *p = line;
    while (*p != '\0' && argc < max_args) {
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '\0') break;
        argv[argc++] = p;
        while (*p != '\0' && *p != ' ' && *p != '\t') p++;
        if (*p != '\0') {
            *p = '\0';
            p++;
        }
    }
    return argc;
}

static void cmd_pwd(int argc, char **argv) {
    (void)argc;
    (void)argv;
    i64 n = syscall3(SYS_GETCWD, (u64)getcwd_buf, sizeof(getcwd_buf), 0);
    if (n < 0) {
        print_error("pwd", 0, n);
        return;
    }
    write_str(getcwd_buf);
    write_str("\n");
}

static void cmd_ls(int argc, char **argv) {
    const char *path = (argc >= 2) ? argv[1] : ".";
    i64 fd = syscall3(SYS_OPEN, (u64)path, 0, 0);
    if (fd < 0) {
        print_error("ls", path, fd);
        return;
    }
    u8 entries[DIRENT_BATCH * DIRENT_SIZE];
    for (;;) {
        i64 count = syscall3(SYS_GETDENTS, (u64)fd, (u64)entries,
                             DIRENT_BATCH);
        if (count < 0) {
            print_error("ls", path, count);
            break;
        }
        if (count == 0) break;
        for (i64 i = 0; i < count; i++) {
            u8 *rec = entries + (u64)i * DIRENT_SIZE;
            u64 name_len = *(u64 *)(rec + 8);
            if (name_len > 48) name_len = 48;
            char name[49];
            for (u64 k = 0; k < name_len; k++) name[k] = (char)rec[16 + k];
            name[name_len] = '\0';
            write_str(name);
            write_str("\n");
        }
    }
    syscall3(SYS_CLOSE, (u64)fd, 0, 0);
}

static void cmd_cd(int argc, char **argv) {
    const char *path = (argc >= 2) ? argv[1] : "/";
    i64 err = syscall3(SYS_CHDIR, (u64)path, 0, 0);
    if (err < 0) print_error("cd", path, err);
}

static void cmd_run(int argc, char **argv) {
    if (argc < 2) {
        write_str("run: usage: run <path> [args...]\n");
        return;
    }
    char *child_argv[MAX_ARGS];
    int child_argc = 0;
    for (int i = 2; i < argc && child_argc < MAX_ARGS; i++) {
        child_argv[child_argc++] = argv[i];
    }
    i64 pid = syscall3(SYS_SPAWN, (u64)argv[1], (u64)child_argv,
                       (u64)child_argc);
    if (pid <= 0) {
        print_error("run", argv[1], pid);
        return;
    }
    u64 status = 0;
    i64 waited = syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0);
    if (waited < 0) {
        print_error("run", argv[1], waited);
        return;
    }
    write_str("run: exit status ");
    write_u64(status);
    write_str("\n");
}

static i64 exec_command(int argc, char **argv) {
    char *child_argv[MAX_ARGS];
    int child_argc = 0;
    for (int i = 2; i < argc && child_argc < MAX_ARGS; i++) {
        child_argv[child_argc++] = argv[i];
    }
    return syscall3(SYS_EXEC, (u64)argv[1], (u64)child_argv,
                    (u64)child_argc);
}

static void cmd_exec(int argc, char **argv) {
    if (argc < 2) {
        write_str("exec: usage: exec <path> [args...]\n");
        return;
    }
    i64 err = exec_command(argc, argv);
    print_error("exec", argv[1], err);
}

static int begin_redirect(const char *path, int *saved_out) {
    *saved_out = -1;
    if (path == 0) return 0;
    i64 fd = syscall3(SYS_OPEN, (u64)path,
                      O_WRONLY | O_CREAT | O_TRUNC, 0);
    if (fd < 0) {
        print_error(">", path, fd);
        return -1;
    }
    i64 saved = syscall3(SYS_DUP, 1, 0, 0);
    if (saved < 0) {
        print_error("dup", 0, saved);
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        return -1;
    }
    i64 err = syscall3(SYS_DUP2, (u64)fd, 1, 0);
    if (err < 0) {
        print_error("dup2", path, err);
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        syscall3(SYS_CLOSE, (u64)saved, 0, 0);
        return -1;
    }
    syscall3(SYS_CLOSE, (u64)fd, 0, 0);
    *saved_out = (int)saved;
    return 0;
}

static void end_redirect(int saved_fd) {
    if (saved_fd < 0) return;
    syscall3(SYS_DUP2, (u64)saved_fd, 1, 0);
    syscall3(SYS_CLOSE, (u64)saved_fd, 0, 0);
}

static void cmd_run_redirect(int argc, char **argv, const char *redir) {
    if (argc < 2) {
        write_str("run: usage: run <path> [args...]\n");
        return;
    }
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) {
        print_error("run", argv[1], pid);
        return;
    }
    if (pid == 0) {
        i64 fd = syscall3(SYS_OPEN, (u64)redir,
                          O_WRONLY | O_CREAT | O_TRUNC, 0);
        if (fd < 0) {
            print_error("run", redir, fd);
            syscall3(SYS_EXIT, 125, 0, 0);
            for (;;) { }
        }
        i64 err = syscall3(SYS_DUP2, (u64)fd, 1, 0);
        if (err < 0) {
            print_error("run", redir, err);
            syscall3(SYS_EXIT, 125, 0, 0);
            for (;;) { }
        }
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        i64 r = exec_command(argc, argv);
        print_error("run", argv[1], r);
        syscall3(SYS_EXIT, 127, 0, 0);
        for (;;) { }
    }
    u64 status = 0;
    i64 waited = syscall3(SYS_WAIT, (u64)pid, (u64)&status, 0);
    if (waited < 0) {
        print_error("run", argv[1], waited);
        return;
    }
    write_str("run: exit status ");
    write_u64(status);
    write_str("\n");
}

static void cmd_exec_redirect(int argc, char **argv, const char *redir) {
    if (argc < 2) {
        write_str("exec: usage: exec <path> [args...]\n");
        return;
    }
    int saved = -1;
    if (begin_redirect(redir, &saved) != 0) return;
    i64 err = exec_command(argc, argv);
    end_redirect(saved);
    print_error("exec", argv[1], err);
}

static void cmd_echo(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (i > 1) write_char(' ');
        write_str(argv[i]);
    }
    write_str("\n");
}

static void cmd_mkdir(int argc, char **argv) {
    if (argc < 2) {
        write_str("mkdir: usage: mkdir <dir>\n");
        return;
    }
    i64 err = syscall3(SYS_MKDIR, (u64)argv[1], 0, 0);
    if (err < 0) print_error("mkdir", argv[1], err);
}

static void cmd_cp(int argc, char **argv) {
    if (argc != 3) {
        write_str("cp: usage: cp <src> <dst>\n");
        return;
    }
    i64 src = syscall3(SYS_OPEN, (u64)argv[1], 0, 0);
    if (src < 0) {
        print_error("cp", argv[1], src);
        return;
    }
    i64 dst = syscall3(SYS_OPEN, (u64)argv[2],
                       O_WRONLY | O_CREAT | O_TRUNC, 0);
    if (dst < 0) {
        print_error("cp", argv[2], dst);
        syscall3(SYS_CLOSE, (u64)src, 0, 0);
        return;
    }
    u8 buf[512];
    int failed = 0;
    for (;;) {
        i64 n = syscall3(SYS_READ, (u64)src, (u64)buf, sizeof(buf));
        if (n < 0) {
            print_error("cp", argv[1], n);
            failed = 1;
            break;
        }
        if (n == 0) break;
        i64 w = syscall3(SYS_FWRITE, (u64)dst, (u64)buf, (u64)n);
        if (w != n) {
            print_error("cp", argv[2], w < 0 ? w : -5);
            failed = 1;
            break;
        }
    }
    syscall3(SYS_CLOSE, (u64)dst, 0, 0);
    syscall3(SYS_CLOSE, (u64)src, 0, 0);
    (void)failed;
}

static void cmd_rm(int argc, char **argv) {
    if (argc < 2) {
        write_str("rm: usage: rm <path>\n");
        return;
    }
    i64 err = syscall3(SYS_UNLINK, (u64)argv[1], 0, 0);
    if (err < 0) print_error("rm", argv[1], err);
}

static void cmd_cat(int argc, char **argv) {
    if (argc < 2) {
        write_str("cat: usage: cat <path>\n");
        return;
    }
    i64 fd = syscall3(SYS_OPEN, (u64)argv[1], 0, 0);
    if (fd < 0) {
        print_error("cat", argv[1], fd);
        return;
    }
    u8 buf[512];
    for (;;) {
        i64 n = syscall3(SYS_READ, (u64)fd, (u64)buf, sizeof(buf));
        if (n < 0) {
            print_error("cat", argv[1], n);
            break;
        }
        if (n == 0) break;
        sys_write((const char *)buf, (u64)n);
    }
    syscall3(SYS_CLOSE, (u64)fd, 0, 0);
}

static void cmd_clear(void) {
    static const char seq[] = "\x1b[2J\x1b[H";
    sys_write(seq, sizeof(seq) - 1);
}

static void cmd_help(void) {
    write_str("commands: pwd ls [path] cd <dir> mkdir <dir> cp <src> <dst> "
              "rm <path> cat <path> run <path> [args...] "
              "exec <path> [args...] echo ... clear help exit; "
              "append > <path> to redirect stdout\n");
}

static int parse_redirect(int *argcp, char **argv, const char **redir_out) {
    int argc = *argcp;
    *redir_out = 0;
    for (int i = 1; i < argc; i++) {
        if (str_eq(argv[i], ">")) {
            if (i + 2 != argc) {
                write_str("sh: redirection must be: command ... > path\n");
                return -1;
            }
            *redir_out = argv[i + 1];
            *argcp = i;
            return 0;
        }
    }
    return 0;
}

static void shell_main(void) {
    char line[MAX_LINE];
    char *argv[MAX_ARGS];
    for (;;) {
        print_prompt();
        int len = read_line(line, (int)sizeof(line));
        if (len == 0) continue;
        int argc = tokenize(line, argv, MAX_ARGS);
        if (argc == 0) continue;
        const char *redir = 0;
        if (parse_redirect(&argc, argv, &redir) != 0) continue;
        if (argc == 0) continue;
        if (str_eq(argv[0], "run") && redir != 0) {
            cmd_run_redirect(argc, argv, redir);
            continue;
        }
        if (str_eq(argv[0], "exec") && redir != 0) {
            cmd_exec_redirect(argc, argv, redir);
            continue;
        }
        int saved = -1;
        if (redir != 0 && begin_redirect(redir, &saved) != 0) continue;
        if (str_eq(argv[0], "pwd")) {
            cmd_pwd(argc, argv);
        } else if (str_eq(argv[0], "ls")) {
            cmd_ls(argc, argv);
        } else if (str_eq(argv[0], "cd")) {
            cmd_cd(argc, argv);
        } else if (str_eq(argv[0], "mkdir")) {
            cmd_mkdir(argc, argv);
        } else if (str_eq(argv[0], "cp")) {
            cmd_cp(argc, argv);
        } else if (str_eq(argv[0], "rm")) {
            cmd_rm(argc, argv);
        } else if (str_eq(argv[0], "cat")) {
            cmd_cat(argc, argv);
        } else if (str_eq(argv[0], "run")) {
            cmd_run(argc, argv);
        } else if (str_eq(argv[0], "exec")) {
            cmd_exec(argc, argv);
        } else if (str_eq(argv[0], "echo")) {
            cmd_echo(argc, argv);
        } else if (str_eq(argv[0], "clear")) {
            cmd_clear();
        } else if (str_eq(argv[0], "help")) {
            cmd_help();
        } else if (str_eq(argv[0], "exit")) {
            write_str("bye\n");
            syscall3(SYS_EXIT, 0, 0, 0);
        } else {
            write_str("sh: unknown command: ");
            write_str(argv[0]);
            write_str("\n");
        }
        end_redirect(saved);
    }
}

void _start(void) {
    shell_main();
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

#ifdef __cplusplus
}
#endif
