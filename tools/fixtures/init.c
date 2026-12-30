/* Freestanding user-space init/shell for Katana.
 *
 * Syscall ABI (src/usermode.nim): rax number, rdi/rsi/rdx args, syscall
 * instruction (rcx/r11 clobbered).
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
#define SYS_PIPE     21
#define SYS_FCNTL    22
#define SYS_SIGNAL   25
#define SYS_KILL     26
#define SYS_GETPID   27
#define SYS_SETPGID  28
#define SYS_GETPGID  29
#define SYS_SETSID   30
#define SYS_GETSID   31
#define SYS_TCGETPGRP 32
#define SYS_TCSETPGRP 33
#define SYS_RENAME    34
#define SYS_RMDIR     35
#define SYS_SYMLINK   36
#define SYS_READLINK  37
#define SYS_LSTAT     38
#define SYS_LINK      39
#define SYS_CHMOD     40
#define SYS_CHOWN     41
#define SYS_UTIME     42
#define SYS_GETUID    43
#define SYS_GETGID    44
#define SYS_SETUID    45
#define SYS_SETGID    46
#define SYS_GETENV    47
#define SYS_SETENV    48
#define SYS_UNSETENV  49
#define SYS_ENV_ENTRY 50

#define SIGINT   2
#define SIGQUIT  3
#define SIGCONT  18
#define SIGSTOP  19
#define SIGTSTP  20
#define SIG_DFL  0
#define SIG_IGN  1

#define WAIT_STOPPED_OPT 1
#define WAIT_NOHANG_OPT 2
#define WAIT_STOPPED_TAG 0x4000000000000000UL
#define ESRCH 3
#define EPERM 13
#define EBUSY 16
#define ENOTTY 25
#define ENOTEMPTY 39
#define ELOOP 40

#define O_WRONLY 1
#define O_RDWR 2
#define O_CREAT 4
#define O_TRUNC 8
#define O_CLOEXEC 16
#define O_NONBLOCK 32

#define ENOENT 2
#define EBADF  9
#define EAGAIN 11
#define EFAULT 14
#define ENOTDIR 20
#define EISDIR 21
#define EINVAL 22
#define EMFILE 24
#define EPIPE  32
#define ENAMETOOLONG 36
#define EEXIST 17
#define EFBIG 27
#define ENOSPC 28
#define EROFS 30
#define ERANGE 34

#define MAX_LINE 120
#define MAX_ARGS 8
#define MAX_TOKENS 24
#define MAX_STAGES 4
#define MAX_JOBS 4
#define JOB_LABEL 48
#define DIRENT_SIZE 64
#define DIRENT_BATCH 16

typedef struct {
    char *argv[MAX_ARGS];
    int argc;
    const char *in_path;
    const char *out_path;
} Stage;

static i64 syscall3(u64 number, u64 a, u64 b, u64 c) {
    i64 ret;
    __asm__ volatile ("syscall"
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
        case EBUSY: return "device or resource busy";
        case EFAULT: return "bad user pointer";
        case ENOTDIR: return "not a directory";
        case EISDIR: return "is a directory";
        case EINVAL: return "invalid argument";
        case EAGAIN: return "resource temporarily unavailable";
        case EMFILE: return "too many open files";
        case EPIPE: return "broken pipe";
        case ENOTEMPTY: return "directory not empty";
        case ELOOP: return "too many levels of symbolic links";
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
    /* The kernel line discipline buffers/echoes canonical input; a read
     * returns at most one completed line, a zero-length EOF/Ctrl-C event, or
     * an interrupted prompt. */
    i64 n = syscall3(SYS_READ, 0, (u64)line, (u64)(max_len - 1));
    if (n <= 0) {
        line[0] = '\0';
        return 0;
    }
    int len = 0;
    while (len < (int)n && line[len] != '\n' && line[len] != '\r') {
        len++;
    }
    line[len] = '\0';
    return len;
}

static int is_env_name_start(char ch) {
    return (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || ch == '_';
}

static int is_env_name_char(char ch) {
    return is_env_name_start(ch) || (ch >= '0' && ch <= '9');
}

static int expand_vars(const char *in, char *out, int cap) {
    int o = 0;
    for (int i = 0; in[i] != '\0'; i++) {
        if (in[i] != '$') {
            if (o >= cap - 1) return -1;
            out[o++] = in[i];
            continue;
        }
        char name[25];
        int nl = 0;
        int j = i + 1;
        if (in[j] == '{') {
            j++;
            while (in[j] != '\0' && in[j] != '}') {
                if (nl >= 24 ||
                    (nl == 0 ? !is_env_name_start(in[j])
                             : !is_env_name_char(in[j]))) {
                    nl = -1;
                    break;
                }
                name[nl++] = in[j++];
            }
            if (nl <= 0 || in[j] != '}') {
                if (o >= cap - 1) return -1;
                out[o++] = '$';
                continue;
            }
            i = j;
        } else {
            if (!is_env_name_start(in[j])) {
                if (o >= cap - 1) return -1;
                out[o++] = '$';
                continue;
            }
            while (is_env_name_char(in[j])) {
                if (nl >= 24) {
                    nl = -1;
                    break;
                }
                name[nl++] = in[j++];
            }
            if (nl <= 0) {
                if (o >= cap - 1) return -1;
                out[o++] = '$';
                continue;
            }
            i = j - 1;
        }
        name[nl] = '\0';
        char val[65];
        i64 n = syscall3(SYS_GETENV, (u64)name, (u64)val, sizeof(val));
        if (n > 0) {
            if (o + (int)n >= cap) return -1;
            for (i64 k = 0; k < n; k++) out[o++] = val[k];
        }
    }
    if (o >= cap) return -1;
    out[o] = '\0';
    return o;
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

typedef struct {
    int active;
    int stopped;
    i64 pid;
    i64 pgid;
    char label[JOB_LABEL];
} Job;

static Job jobs[MAX_JOBS];
static i64 shell_pid = 0;
static i64 shell_pgid = 0;

static i64 make_group_leader(i64 pid) {
    i64 pgid = pid;
    syscall3(SYS_SETPGID, (u64)pid, (u64)pgid, 0);
    return pgid;
}

static void set_foreground(i64 pgid) {
    if (pgid > 0) syscall3(SYS_TCSETPGRP, 0, (u64)pgid, 0);
}

static void job_label_build(char **tokens, int ntokens, char *out, int cap) {
    int n = 0;
    for (int i = 0; i < ntokens; i++) {
        if (i > 0 && n < cap - 1) out[n++] = ' ';
        const char *t = tokens[i];
        while (*t != '\0' && n < cap - 1) out[n++] = *t++;
        if (n >= cap - 1) break;
    }
    out[n] = '\0';
}

static int job_alloc(void) {
    for (int i = 0; i < MAX_JOBS; i++) {
        if (!jobs[i].active) return i;
    }
    return -1;
}

static void job_print(int idx, const char *state) {
    write_str("[");
    write_u64((u64)(idx + 1));
    write_str("] ");
    write_str(state);
    write_str(" ");
    write_str(jobs[idx].label);
    write_str("\n");
}

static int job_add(i64 pid, i64 pgid, int stopped, const char *label) {
    int idx = job_alloc();
    if (idx < 0) {
        write_str("sh: too many jobs\n");
        return -1;
    }
    jobs[idx].active = 1;
    jobs[idx].stopped = stopped;
    jobs[idx].pid = pid;
    jobs[idx].pgid = pgid;
    int n = 0;
    while (label[n] != '\0' && n < JOB_LABEL - 1) {
        jobs[idx].label[n] = label[n];
        n++;
    }
    jobs[idx].label[n] = '\0';
    return idx;
}

static void job_poll(int notify) {
    for (int i = 0; i < MAX_JOBS; i++) {
        if (!jobs[i].active || jobs[i].stopped) continue;
        u64 st = 0;
        u64 opts = WAIT_NOHANG_OPT | WAIT_STOPPED_OPT;
        i64 w = syscall3(SYS_WAIT, (u64)jobs[i].pid, (u64)&st, opts);
        if (w == 0 || w < 0) continue;
        if ((st & WAIT_STOPPED_TAG) != 0) {
            jobs[i].stopped = 1;
            if (notify) job_print(i, "Stopped");
        } else {
            jobs[i].active = 0;
            if (notify) {
                write_str("[");
                write_u64((u64)(i + 1));
                write_str("] Done ");
                write_u64(st);
                write_str("\n");
            }
        }
    }
}

static int job_select(int argc, char **argv, const char *cmd) {
    if (argc >= 2) {
        const char *s = argv[1];
        u64 value = 0;
        int digits = 0;
        while (*s >= '0' && *s <= '9') {
            value = value * 10 + (u64)(*s - '0');
            s++;
            digits++;
        }
        if (digits == 0 || *s != '\0' || value == 0 ||
            value > MAX_JOBS) {
            write_str(cmd);
            write_str(": no such job ");
            write_str(argv[1]);
            write_str("\n");
            return -1;
        }
        int idx = (int)value - 1;
        if (!jobs[idx].active) {
            write_str(cmd);
            write_str(": no such job ");
            write_str(argv[1]);
            write_str("\n");
            return -1;
        }
        return idx;
    }
    int found = -1;
    for (int i = 0; i < MAX_JOBS; i++) {
        if (jobs[i].active) found = i;
    }
    if (found < 0) {
        write_str(cmd);
        write_str(": no current job\n");
    }
    return found;
}

static void cmd_jobs(void) {
    job_poll(0);
    for (int i = 0; i < MAX_JOBS; i++) {
        if (!jobs[i].active) continue;
        job_print(i, jobs[i].stopped ? "Stopped" : "Running");
    }
}

static void cmd_fg(int argc, char **argv) {
    int idx = job_select(argc, argv, "fg");
    if (idx < 0) return;
    Job *j = &jobs[idx];
    set_foreground(j->pgid);
    if (j->stopped) {
        syscall3(SYS_KILL, (u64)(-(i64)j->pgid), SIGCONT, 0);
        j->stopped = 0;
    }
    u64 st = 0;
    i64 w = syscall3(SYS_WAIT, (u64)j->pid, (u64)&st, WAIT_STOPPED_OPT);
    set_foreground(shell_pgid);
    if (w < 0) {
        print_error("fg", 0, w);
        return;
    }
    if ((st & WAIT_STOPPED_TAG) != 0) {
        j->stopped = 1;
        job_print(idx, "Stopped");
        return;
    }
    j->active = 0;
    write_str("fg: exit status ");
    write_u64(st);
    write_str("\n");
}

static void cmd_bg(int argc, char **argv) {
    int idx = job_select(argc, argv, "bg");
    if (idx < 0) return;
    Job *j = &jobs[idx];
    if (j->stopped) {
        syscall3(SYS_KILL, (u64)(-(i64)j->pgid), SIGCONT, 0);
        j->stopped = 0;
    }
    job_print(idx, "Running");
}

static void foreground_wait(i64 pid, const char *label, const char *prefix) {
    u64 st = 0;
    i64 w = syscall3(SYS_WAIT, (u64)pid, (u64)&st, WAIT_STOPPED_OPT);
    set_foreground(shell_pgid);
    if (w < 0) {
        print_error(prefix, 0, w);
        return;
    }
    if ((st & WAIT_STOPPED_TAG) != 0) {
        int idx = job_add(pid, make_group_leader(pid), 1, label);
        if (idx >= 0) job_print(idx, "Stopped");
        return;
    }
    write_str(prefix);
    write_str(": exit status ");
    write_u64(st);
    write_str("\n");
}

static void shell_init_job_control(void) {
    syscall3(SYS_SIGNAL, SIGINT, SIG_IGN, 0);
    syscall3(SYS_SIGNAL, SIGQUIT, SIG_IGN, 0);
    syscall3(SYS_SIGNAL, SIGTSTP, SIG_IGN, 0);
    shell_pid = syscall3(SYS_GETPID, 0, 0, 0);
    i64 sid = syscall3(SYS_SETSID, 0, 0, 0);
    if (sid >= 0) {
        shell_pgid = shell_pid;
    } else {
        shell_pgid = syscall3(SYS_GETPGID, 0, 0, 0);
        if (shell_pgid <= 0) shell_pgid = shell_pid;
    }
    set_foreground(shell_pgid);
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

static void cmd_run(int argc, char **argv, const char *label) {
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
    make_group_leader(pid);
    set_foreground(pid);
    foreground_wait(pid, label, "run");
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

static int redirect_one(int target, const char *path, u64 flags,
                        const char *op, int *saved_target) {
    *saved_target = -1;
    if (path == 0) return 0;
    i64 fd = syscall3(SYS_OPEN, (u64)path, flags, 0);
    if (fd < 0) {
        print_error(op, path, fd);
        return -1;
    }
    i64 saved = syscall3(SYS_DUP, (u64)target, 0, 0);
    if (saved < 0) {
        print_error("dup", 0, saved);
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        return -1;
    }
    i64 err = syscall3(SYS_DUP2, (u64)fd, (u64)target, 0);
    if (err < 0) {
        print_error("dup2", path, err);
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        syscall3(SYS_CLOSE, (u64)saved, 0, 0);
        return -1;
    }
    syscall3(SYS_CLOSE, (u64)fd, 0, 0);
    *saved_target = (int)saved;
    return 0;
}

static int begin_redirect2(const char *in_path, const char *out_path,
                           int *saved_in, int *saved_out) {
    *saved_in = -1;
    *saved_out = -1;
    if (redirect_one(0, in_path, 0, "<", saved_in) != 0) return -1;
    if (redirect_one(1, out_path, O_WRONLY | O_CREAT | O_TRUNC, ">",
                     saved_out) != 0) {
        if (*saved_in >= 0) {
            syscall3(SYS_DUP2, (u64)*saved_in, 0, 0);
            syscall3(SYS_CLOSE, (u64)*saved_in, 0, 0);
            *saved_in = -1;
        }
        return -1;
    }
    return 0;
}

static void end_redirect2(int saved_in, int saved_out) {
    if (saved_out >= 0) {
        syscall3(SYS_DUP2, (u64)saved_out, 1, 0);
        syscall3(SYS_CLOSE, (u64)saved_out, 0, 0);
    }
    if (saved_in >= 0) {
        syscall3(SYS_DUP2, (u64)saved_in, 0, 0);
        syscall3(SYS_CLOSE, (u64)saved_in, 0, 0);
    }
}

static void cmd_run_redirect2(int argc, char **argv, const char *in_path,
                              const char *out_path, const char *label) {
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
        if (in_path != 0) {
            i64 fd = syscall3(SYS_OPEN, (u64)in_path, 0, 0);
            if (fd < 0) {
                print_error("run", in_path, fd);
                syscall3(SYS_EXIT, 125, 0, 0);
                for (;;) { }
            }
            if (syscall3(SYS_DUP2, (u64)fd, 0, 0) < 0) {
                print_error("run", in_path, -EBADF);
                syscall3(SYS_EXIT, 125, 0, 0);
                for (;;) { }
            }
            syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        }
        if (out_path != 0) {
            i64 fd = syscall3(SYS_OPEN, (u64)out_path,
                              O_WRONLY | O_CREAT | O_TRUNC, 0);
            if (fd < 0) {
                print_error("run", out_path, fd);
                syscall3(SYS_EXIT, 125, 0, 0);
                for (;;) { }
            }
            if (syscall3(SYS_DUP2, (u64)fd, 1, 0) < 0) {
                print_error("run", out_path, -EBADF);
                syscall3(SYS_EXIT, 125, 0, 0);
                for (;;) { }
            }
            syscall3(SYS_CLOSE, (u64)fd, 0, 0);
        }
        i64 r = exec_command(argc, argv);
        print_error("run", argv[1], r);
        syscall3(SYS_EXIT, 127, 0, 0);
        for (;;) { }
    }
    make_group_leader(pid);
    set_foreground(pid);
    foreground_wait(pid, label, "run");
}

static void cmd_exec_redirect2(int argc, char **argv, const char *in_path,
                               const char *out_path) {
    if (argc < 2) {
        write_str("exec: usage: exec <path> [args...]\n");
        return;
    }
    int saved_in = -1;
    int saved_out = -1;
    if (begin_redirect2(in_path, out_path, &saved_in, &saved_out) != 0) return;
    i64 err = exec_command(argc, argv);
    end_redirect2(saved_in, saved_out);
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

static void cmd_mv(int argc, char **argv) {
    if (argc != 3) {
        write_str("mv: usage: mv <src> <dst>\n");
        return;
    }
    i64 err = syscall3(SYS_RENAME, (u64)argv[1], (u64)argv[2], 0);
    if (err < 0) print_error("mv", argv[1], err);
}

static void cmd_rmdir(int argc, char **argv) {
    if (argc < 2) {
        write_str("rmdir: usage: rmdir <dir>\n");
        return;
    }
    i64 err = syscall3(SYS_RMDIR, (u64)argv[1], 0, 0);
    if (err < 0) print_error("rmdir", argv[1], err);
}

static void cmd_ln(int argc, char **argv) {
    if (argc == 4 && str_eq(argv[1], "-s")) {
        i64 err = syscall3(SYS_SYMLINK, (u64)argv[2], (u64)argv[3], 0);
        if (err < 0) print_error("ln", argv[3], err);
        return;
    }
    if (argc == 3) {
        i64 err = syscall3(SYS_LINK, (u64)argv[1], (u64)argv[2], 0);
        if (err < 0) print_error("ln", argv[2], err);
        return;
    }
    write_str("ln: usage: ln [-s] <target> <link>\n");
}

static void cmd_readlink(int argc, char **argv) {
    if (argc < 2) {
        write_str("readlink: usage: readlink <path>\n");
        return;
    }
    char buf[128];
    i64 n = syscall3(SYS_READLINK, (u64)argv[1], (u64)buf, sizeof(buf));
    if (n < 0) {
        print_error("readlink", argv[1], n);
        return;
    }
    sys_write(buf, (u64)n);
    write_char('\n');
}

static int parse_u64_base(const char *s, int base, u64 *out) {
    u64 value = 0;
    int digits = 0;
    if (*s == '\0') return 0;
    while (*s != '\0') {
        int d;
        if (*s >= '0' && *s <= '9') d = *s - '0';
        else if (base == 16 && *s >= 'a' && *s <= 'f') d = *s - 'a' + 10;
        else if (base == 16 && *s >= 'A' && *s <= 'F') d = *s - 'A' + 10;
        else return 0;
        if (d >= base) return 0;
        value = value * (u64)base + (u64)d;
        digits++;
        s++;
    }
    if (digits == 0) return 0;
    *out = value;
    return 1;
}

static void cmd_chmod(int argc, char **argv) {
    if (argc != 3) {
        write_str("chmod: usage: chmod <mode> <path>\n");
        return;
    }
    u64 mode = 0;
    if (!parse_u64_base(argv[1], 8, &mode)) {
        write_str("chmod: invalid mode: ");
        write_str(argv[1]);
        write_str("\n");
        return;
    }
    i64 err = syscall3(SYS_CHMOD, (u64)argv[2], mode, 0);
    if (err < 0) print_error("chmod", argv[2], err);
}

static void cmd_chown(int argc, char **argv) {
    if (argc != 4) {
        write_str("chown: usage: chown <uid> <gid> <path>\n");
        return;
    }
    u64 uid = 0;
    u64 gid = 0;
    if (!parse_u64_base(argv[1], 10, &uid) ||
        !parse_u64_base(argv[2], 10, &gid)) {
        write_str("chown: invalid uid or gid\n");
        return;
    }
    i64 err = syscall3(SYS_CHOWN, (u64)argv[3], uid, gid);
    if (err < 0) print_error("chown", argv[3], err);
}

static void cmd_touch(int argc, char **argv) {
    if (argc < 2) {
        write_str("touch: usage: touch <path>...\n");
        return;
    }
    for (int i = 1; i < argc; i++) {
        i64 err = syscall3(SYS_UTIME, (u64)argv[i], 0, 0);
        if (err < 0) print_error("touch", argv[i], err);
    }
}

static void cmd_id(int argc, char **argv) {
    (void)argc;
    (void)argv;
    i64 uid = syscall3(SYS_GETUID, 0, 0, 0);
    i64 gid = syscall3(SYS_GETGID, 0, 0, 0);
    write_str("uid=");
    write_u64((u64)uid);
    write_str(" gid=");
    write_u64((u64)gid);
    write_str("\n");
}

static i64 write_all_stdout(const u8 *buf, u64 len) {
    u64 off = 0;
    while (off < len) {
        i64 n = syscall3(SYS_WRITE, (u64)(buf + off), len - off, 0);
        if (n < 0) return n;
        if (n == 0) return -5;
        off += (u64)n;
    }
    return (i64)off;
}

static void cmd_cat(int argc, char **argv) {
    i64 fd = 0;
    const char *path = 0;
    if (argc >= 2) {
        path = argv[1];
        fd = syscall3(SYS_OPEN, (u64)path, 0, 0);
        if (fd < 0) {
            print_error("cat", path, fd);
            return;
        }
    }
    u8 buf[512];
    for (;;) {
        i64 n = syscall3(SYS_READ, (u64)fd, (u64)buf, sizeof(buf));
        if (n < 0) {
            print_error("cat", path != 0 ? path : "stdin", n);
            break;
        }
        if (n == 0) break;
        i64 w = write_all_stdout(buf, (u64)n);
        if (w < 0) {
            print_error("cat", path != 0 ? path : "stdin", w);
            break;
        }
    }
    if (argc >= 2) syscall3(SYS_CLOSE, (u64)fd, 0, 0);
}

static void cmd_export(int argc, char **argv) {
    if (argc < 2) {
        write_str("export: usage: export NAME=value...\n");
        return;
    }
    for (int a = 1; a < argc; a++) {
        const char *spec = argv[a];
        int eq = -1;
        for (int i = 0; spec[i] != '\0'; i++) {
            if (spec[i] == '=') {
                eq = i;
                break;
            }
        }
        if (eq <= 0 || eq > 24) {
            write_str("export: invalid assignment: ");
            write_str(spec);
            write_str("\n");
            continue;
        }
        char name[25];
        for (int i = 0; i < eq; i++) name[i] = spec[i];
        name[eq] = '\0';
        i64 err = syscall3(SYS_SETENV, (u64)name, (u64)(spec + eq + 1), 1);
        if (err < 0) print_error("export", spec, err);
    }
}

static void cmd_unset(int argc, char **argv) {
    if (argc < 2) {
        write_str("unset: usage: unset NAME...\n");
        return;
    }
    for (int a = 1; a < argc; a++) {
        i64 err = syscall3(SYS_UNSETENV, (u64)argv[a], 0, 0);
        if (err < 0) print_error("unset", argv[a], err);
    }
}

static void cmd_env(void) {
    u8 buf[128];
    for (u64 idx = 0;; idx++) {
        i64 n = syscall3(SYS_ENV_ENTRY, idx, (u64)buf, sizeof(buf));
        if (n == -ENOENT) break;
        if (n < 0) {
            print_error("env", 0, n);
            break;
        }
        i64 w = write_all_stdout(buf, (u64)n);
        if (w < 0) {
            print_error("env", 0, w);
            break;
        }
        write_char('\n');
    }
}

static void cmd_clear(void) {
    static const char seq[] = "\x1b[2J\x1b[H";
    sys_write(seq, sizeof(seq) - 1);
}

static void cmd_help(void) {
    write_str("commands: pwd ls [path] cd <dir> mkdir <dir> cp <src> <dst> "
              "rm <path> mv <src> <dst> rmdir <dir> ln [-s] <target> <link> "
              "readlink <path> chmod <mode> <path> chown <uid> <gid> <path> "
              "touch <path>... id cat [path] run <path> [args...] "
              "exec <path> [args...] export NAME=value unset NAME env "
              "echo ... clear help exit jobs fg [id] bg [id]; "
              "< <path> input redirect, > <path> output redirect, "
              "| pipeline, & background; $NAME/${NAME} expands environment\n");
}

static void run_builtin(int argc, char **argv) {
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
    } else if (str_eq(argv[0], "mv")) {
        cmd_mv(argc, argv);
    } else if (str_eq(argv[0], "rmdir")) {
        cmd_rmdir(argc, argv);
    } else if (str_eq(argv[0], "ln")) {
        cmd_ln(argc, argv);
    } else if (str_eq(argv[0], "readlink")) {
        cmd_readlink(argc, argv);
    } else if (str_eq(argv[0], "chmod")) {
        cmd_chmod(argc, argv);
    } else if (str_eq(argv[0], "chown")) {
        cmd_chown(argc, argv);
    } else if (str_eq(argv[0], "touch")) {
        cmd_touch(argc, argv);
    } else if (str_eq(argv[0], "id")) {
        cmd_id(argc, argv);
    } else if (str_eq(argv[0], "export")) {
        cmd_export(argc, argv);
    } else if (str_eq(argv[0], "unset")) {
        cmd_unset(argc, argv);
    } else if (str_eq(argv[0], "env")) {
        cmd_env();
    } else if (str_eq(argv[0], "cat")) {
        cmd_cat(argc, argv);
    } else if (str_eq(argv[0], "echo")) {
        cmd_echo(argc, argv);
    } else if (str_eq(argv[0], "clear")) {
        cmd_clear();
    } else if (str_eq(argv[0], "help")) {
        cmd_help();
    } else if (str_eq(argv[0], "jobs")) {
        cmd_jobs();
    } else if (str_eq(argv[0], "fg")) {
        cmd_fg(argc, argv);
    } else if (str_eq(argv[0], "bg")) {
        cmd_bg(argc, argv);
    } else {
        write_str("sh: unknown command: ");
        write_str(argv[0]);
        write_str("\n");
    }
}

static int parse_pipeline(char **tokens, int ntokens, Stage *stages,
                          int max_stages) {
    int nstages = 0;
    int i = 0;
    while (i < ntokens) {
        if (nstages >= max_stages) {
            write_str("sh: too many pipeline stages\n");
            return -1;
        }
        Stage *s = &stages[nstages];
        s->argc = 0;
        s->in_path = 0;
        s->out_path = 0;
        for (;;) {
            if (i >= ntokens) break;
            if (str_eq(tokens[i], "&")) {
                write_str("sh: & must follow a command\n");
                return -1;
            }
            if (str_eq(tokens[i], "|")) {
                if (s->argc == 0) {
                    write_str("sh: empty pipeline stage\n");
                    return -1;
                }
                i++;
                if (i >= ntokens) {
                    write_str("sh: trailing pipe\n");
                    return -1;
                }
                break;
            }
            if (str_eq(tokens[i], "<") || str_eq(tokens[i], ">")) {
                int is_in = str_eq(tokens[i], "<");
                if (i + 1 >= ntokens ||
                    str_eq(tokens[i + 1], "|") ||
                    str_eq(tokens[i + 1], "<") ||
                    str_eq(tokens[i + 1], ">")) {
                    write_str("sh: redirection requires a path\n");
                    return -1;
                }
                if (is_in) {
                    if (s->in_path != 0) {
                        write_str("sh: duplicate input redirection\n");
                        return -1;
                    }
                    s->in_path = tokens[i + 1];
                } else {
                    if (s->out_path != 0) {
                        write_str("sh: duplicate output redirection\n");
                        return -1;
                    }
                    s->out_path = tokens[i + 1];
                }
                i += 2;
                continue;
            }
            if (s->argc >= MAX_ARGS) {
                write_str("sh: too many arguments\n");
                return -1;
            }
            s->argv[s->argc++] = tokens[i];
            i++;
        }
        if (s->argc == 0) {
            write_str("sh: missing command\n");
            return -1;
        }
        nstages++;
    }
    return nstages;
}

static void pipeline_exec_stage(Stage *stage) {
    int is_run = str_eq(stage->argv[0], "run");
    int is_exec = str_eq(stage->argv[0], "exec");
    if (is_run || is_exec) {
        if (stage->argc < 2) {
            write_str(is_run ? "run: usage: run <path> [args...]\n"
                             : "exec: usage: exec <path> [args...]\n");
            syscall3(SYS_EXIT, 125, 0, 0);
            for (;;) { }
        }
        i64 r = exec_command(stage->argc, stage->argv);
        print_error(is_run ? "run" : "exec", stage->argv[1], r);
        syscall3(SYS_EXIT, 127, 0, 0);
        for (;;) { }
    }
    if (str_eq(stage->argv[0], "exit")) {
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    run_builtin(stage->argc, stage->argv);
}

static void pipeline_body(Stage *stages, int nstages) {
    int pids[MAX_STAGES];
    int npids = 0;
    int prev_read = -1;
    for (int i = 0; i < nstages; i++) {
        int next_read = -1;
        int next_write = -1;
        if (i < nstages - 1) {
            u64 fds[2];
            fds[0] = 0;
            fds[1] = 0;
            i64 r = syscall3(SYS_PIPE, (u64)fds, 0, 0);
            if (r < 0) {
                print_error("pipe", 0, r);
                if (prev_read >= 0) syscall3(SYS_CLOSE, (u64)prev_read, 0, 0);
                for (int k = 0; k < npids; k++) {
                    u64 st = 0;
                    syscall3(SYS_WAIT, (u64)pids[k], (u64)&st, 0);
                }
                return;
            }
            next_read = (int)fds[0];
            next_write = (int)fds[1];
        }
        i64 pid = syscall3(SYS_FORK, 0, 0, 0);
        if (pid < 0) {
            print_error("fork", 0, pid);
            if (prev_read >= 0) syscall3(SYS_CLOSE, (u64)prev_read, 0, 0);
            if (next_read >= 0) syscall3(SYS_CLOSE, (u64)next_read, 0, 0);
            if (next_write >= 0) syscall3(SYS_CLOSE, (u64)next_write, 0, 0);
            for (int k = 0; k < npids; k++) {
                u64 st = 0;
                syscall3(SYS_WAIT, (u64)pids[k], (u64)&st, 0);
            }
            return;
        }
        if (pid == 0) {
            if (prev_read >= 0) {
                if (syscall3(SYS_DUP2, (u64)prev_read, 0, 0) < 0) {
                    syscall3(SYS_EXIT, 125, 0, 0);
                    for (;;) { }
                }
                syscall3(SYS_CLOSE, (u64)prev_read, 0, 0);
            }
            if (next_write >= 0) {
                if (syscall3(SYS_DUP2, (u64)next_write, 1, 0) < 0) {
                    syscall3(SYS_EXIT, 125, 0, 0);
                    for (;;) { }
                }
                syscall3(SYS_CLOSE, (u64)next_write, 0, 0);
            }
            if (next_read >= 0) syscall3(SYS_CLOSE, (u64)next_read, 0, 0);
            if (stages[i].in_path != 0) {
                i64 fd = syscall3(SYS_OPEN, (u64)stages[i].in_path, 0, 0);
                if (fd < 0) {
                    print_error("<", stages[i].in_path, fd);
                    syscall3(SYS_EXIT, 125, 0, 0);
                    for (;;) { }
                }
                syscall3(SYS_DUP2, (u64)fd, 0, 0);
                syscall3(SYS_CLOSE, (u64)fd, 0, 0);
            }
            if (stages[i].out_path != 0) {
                i64 fd = syscall3(SYS_OPEN, (u64)stages[i].out_path,
                                  O_WRONLY | O_CREAT | O_TRUNC, 0);
                if (fd < 0) {
                    print_error(">", stages[i].out_path, fd);
                    syscall3(SYS_EXIT, 125, 0, 0);
                    for (;;) { }
                }
                syscall3(SYS_DUP2, (u64)fd, 1, 0);
                syscall3(SYS_CLOSE, (u64)fd, 0, 0);
            }
            pipeline_exec_stage(&stages[i]);
            syscall3(SYS_EXIT, 0, 0, 0);
            for (;;) { }
        }
        if (prev_read >= 0) syscall3(SYS_CLOSE, (u64)prev_read, 0, 0);
        if (next_write >= 0) syscall3(SYS_CLOSE, (u64)next_write, 0, 0);
        prev_read = next_read;
        pids[npids++] = (int)pid;
    }
    if (prev_read >= 0) syscall3(SYS_CLOSE, (u64)prev_read, 0, 0);
    int failed = 0;
    u64 last = 0;
    for (int i = 0; i < npids; i++) {
        u64 st = 0;
        i64 w = syscall3(SYS_WAIT, (u64)pids[i], (u64)&st, 0);
        if (w < 0) {
            print_error("wait", 0, w);
            failed = 1;
            continue;
        }
        if (st != 0) {
            failed = 1;
            last = st;
        }
    }
    if (failed) {
        write_str("sh: pipeline exit status ");
        write_u64(last);
        write_str("\n");
    }
}

static void stage_exec_child(Stage *stage) {
    if (stage->in_path != 0) {
        i64 fd = syscall3(SYS_OPEN, (u64)stage->in_path, 0, 0);
        if (fd < 0) {
            print_error("<", stage->in_path, fd);
            syscall3(SYS_EXIT, 125, 0, 0);
            for (;;) { }
        }
        syscall3(SYS_DUP2, (u64)fd, 0, 0);
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
    }
    if (stage->out_path != 0) {
        i64 fd = syscall3(SYS_OPEN, (u64)stage->out_path,
                          O_WRONLY | O_CREAT | O_TRUNC, 0);
        if (fd < 0) {
            print_error(">", stage->out_path, fd);
            syscall3(SYS_EXIT, 125, 0, 0);
            for (;;) { }
        }
        syscall3(SYS_DUP2, (u64)fd, 1, 0);
        syscall3(SYS_CLOSE, (u64)fd, 0, 0);
    }
    pipeline_exec_stage(stage);
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

static void cmd_pipeline(Stage *stages, int nstages, const char *label) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) {
        print_error("fork", 0, pid);
        return;
    }
    if (pid == 0) {
        make_group_leader(0);
        pipeline_body(stages, nstages);
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    make_group_leader(pid);
    set_foreground(pid);
    u64 st = 0;
    i64 w = syscall3(SYS_WAIT, (u64)pid, (u64)&st, WAIT_STOPPED_OPT);
    set_foreground(shell_pgid);
    if (w < 0) {
        print_error("wait", 0, w);
        return;
    }
    if ((st & WAIT_STOPPED_TAG) != 0) {
        int idx = job_add(pid, make_group_leader(pid), 1, label);
        if (idx >= 0) job_print(idx, "Stopped");
    }
}

static void cmd_background_single(Stage *stage, const char *label) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) {
        print_error("fork", 0, pid);
        return;
    }
    if (pid == 0) {
        make_group_leader(0);
        stage_exec_child(stage);
    }
    make_group_leader(pid);
    int idx = job_add(pid, pid, 0, label);
    if (idx >= 0) {
        write_str("[");
        write_u64((u64)(idx + 1));
        write_str("] ");
        write_u64((u64)pid);
        write_str("\n");
    }
}

static void cmd_background_pipeline(Stage *stages, int nstages,
                                    const char *label) {
    i64 pid = syscall3(SYS_FORK, 0, 0, 0);
    if (pid < 0) {
        print_error("fork", 0, pid);
        return;
    }
    if (pid == 0) {
        make_group_leader(0);
        pipeline_body(stages, nstages);
        syscall3(SYS_EXIT, 0, 0, 0);
        for (;;) { }
    }
    make_group_leader(pid);
    int idx = job_add(pid, pid, 0, label);
    if (idx >= 0) {
        write_str("[");
        write_u64((u64)(idx + 1));
        write_str("] ");
        write_u64((u64)pid);
        write_str("\n");
    }
}

static void run_single(Stage *stage, const char *label) {
    int argc = stage->argc;
    char **argv = stage->argv;
    const char *in_path = stage->in_path;
    const char *out_path = stage->out_path;
    int has_redir = (in_path != 0 || out_path != 0);
    if (str_eq(argv[0], "run")) {
        if (has_redir) {
            cmd_run_redirect2(argc, argv, in_path, out_path, label);
        } else {
            cmd_run(argc, argv, label);
        }
        return;
    }
    if (str_eq(argv[0], "exec") && has_redir) {
        cmd_exec_redirect2(argc, argv, in_path, out_path);
        return;
    }
    int saved_in = -1;
    int saved_out = -1;
    if (has_redir &&
        begin_redirect2(in_path, out_path, &saved_in, &saved_out) != 0) {
        return;
    }
    if (str_eq(argv[0], "exec")) {
        cmd_exec(argc, argv);
    } else if (str_eq(argv[0], "exit")) {
        write_str("bye\n");
        syscall3(SYS_EXIT, 0, 0, 0);
    } else {
        run_builtin(argc, argv);
    }
    end_redirect2(saved_in, saved_out);
}

static void shell_main(void) {
    char line[MAX_LINE];
    char expanded[MAX_LINE * 2];
    char *tokens[MAX_TOKENS];
    Stage stages[MAX_STAGES];
    char label[JOB_LABEL];
    for (;;) {
        job_poll(1);
        print_prompt();
        int len = read_line(line, (int)sizeof(line));
        if (len == 0) continue;
        if (expand_vars(line, expanded, (int)sizeof(expanded)) < 0) {
            write_str("sh: line too long\n");
            continue;
        }
        int ntokens = tokenize(expanded, tokens, MAX_TOKENS);
        if (ntokens == 0) continue;
        int background = 0;
        if (str_eq(tokens[ntokens - 1], "&")) {
            background = 1;
            ntokens--;
            if (ntokens == 0) {
                write_str("sh: & must follow a command\n");
                continue;
            }
        }
        job_label_build(tokens, ntokens, label, JOB_LABEL);
        int nstages = parse_pipeline(tokens, ntokens, stages, MAX_STAGES);
        if (nstages <= 0) continue;
        if (background) {
            if (nstages == 1) {
                cmd_background_single(&stages[0], label);
            } else {
                cmd_background_pipeline(stages, nstages, label);
            }
        } else if (nstages == 1) {
            run_single(&stages[0], label);
        } else {
            cmd_pipeline(stages, nstages, label);
        }
    }
}

void _start(void) {
    /* Interactive shell ignores SIGINT/SIGQUIT/SIGTSTP and owns the
     * controlling terminal as a session leader. Forked/spawned children start
     * with default actions and their own process groups for foreground jobs. */
    shell_init_job_control();
    shell_main();
    syscall3(SYS_EXIT, 0, 0, 0);
    for (;;) { }
}

#ifdef __cplusplus
}
#endif
