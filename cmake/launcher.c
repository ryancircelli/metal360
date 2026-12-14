// SPDX-License-Identifier: 0BSD
// Launcher of a metal360 app (CFBundleExecutable). It reads every name from Info.plist, so one launcher
// serves every game:
//   Metal360Game          name of the game executable in Contents/MacOS
//   Metal360SupportName   folder under ~/Library/Application Support and ~/Library/Logs
//   Metal360DataPath      optional external game data folder (game/, update/, content/)
//   Metal360DataEnv       environment variable that overrides the data folder
// The game runs as a child (not exec'ed): macOS privacy checks attribute a child's file access to the app. Idea and the
// signal forwarder from nxnative's dm/mac/launcher.c (MIT, Copyright (c) 2026 seedds); see NOTICE.
// Data folder, first match wins: $<Metal360DataEnv>, support/data_path.txt, Metal360DataPath,
// Contents/Resources/data. Settings file: support/<game>.toml when present. Extra options: support/args.txt, one
// option per line, then the command line.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char** environ;
static volatile pid_t g_child;
static volatile sig_atomic_t g_forwarded_sig, g_forwarded_from;

static void forward(int sig, siginfo_t* info, void* ctx) {
  (void)ctx;
  g_forwarded_sig = sig;
  g_forwarded_from = info ? info->si_pid : 0;
  if (g_child > 0) kill(g_child, sig);
}

// One line per run in <logs>/launcher.log: how the game ended, and who sent any signal passed on to it.
static void log_exit(const char* logs, pid_t pid, int status) {
  char path[PATH_MAX];
  snprintf(path, sizeof path, "%s/launcher.log", logs);
  FILE* f = fopen(path, "a");
  if (!f) return;
  time_t now = time(NULL);
  char when[32];
  strftime(when, sizeof when, "%Y-%m-%d %H:%M:%S", localtime(&now));
  fprintf(f, "%s game pid %d ", when, (int)pid);
  if (WIFEXITED(status)) fprintf(f, "exited with code %d", WEXITSTATUS(status));
  else if (WIFSIGNALED(status)) fprintf(f, "killed by signal %d (%s)", WTERMSIG(status), strsignal(WTERMSIG(status)));
  else fprintf(f, "ended with status %d", status);
  if (g_forwarded_sig) fprintf(f, "; launcher passed on signal %d (%s) from process %d", (int)g_forwarded_sig,
                               strsignal(g_forwarded_sig), (int)g_forwarded_from);
  fputc('\n', f);
  fclose(f);
}

static int plist_string(const char* key, char* out, size_t n) {
  CFBundleRef b = CFBundleGetMainBundle();
  if (!b) return 0;
  CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
  CFTypeRef v = CFBundleGetValueForInfoDictionaryKey(b, k);
  CFRelease(k);
  if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return 0;
  return CFStringGetCString((CFStringRef)v, out, (CFIndex)n, kCFStringEncodingUTF8);
}

static int env_truthy(const char* name) {
  const char* v = getenv(name);
  return v && v[0] && strcmp(v, "0") != 0;
}

// A Finder launch has no terminal: say what went wrong in a dialog as well as on stderr (unless METAL360_NO_DIALOG).
static int fail(int code, const char* msg) {
  fprintf(stderr, "launcher: %s\n", msg);
  if (env_truthy("METAL360_NO_DIALOG")) return code;  // test and prep runs: stderr and the exit status only
  char title[128] = "metal360";
  plist_string("CFBundleName", title, sizeof title);
  char* argv[] = {"osascript", "-e", "on run a\ndisplay alert (item 1 of a) message (item 2 of a) as critical\nend run",
                  title, (char*)msg, NULL};
  pid_t pid;
  int st;
  if (posix_spawnp(&pid, "osascript", NULL, NULL, argv, environ) == 0)
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
  return code;
}

// Holding Option while opening the app asks how many copies to start; nothing runs when Option is not held.
// Returns 1 to continue launching, 0 when cancelled.
static int maybe_pick_split_screen(void) {
  if (env_truthy("METAL360_NO_DIALOG")) return 1;
  if (getenv("REX_INSTANCE") || getenv("BO2_INSTANCE") || getenv("REX_SPLIT_SCREEN_COPIES")) return 1;
  int option_held = env_truthy("METAL360_OPTION_PICKER");
  unsetenv("METAL360_OPTION_PICKER");
  if (!option_held) {
    CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    option_held = (flags & kCGEventFlagMaskAlternate) != 0;
  }
  if (!option_held) return 1;

  char title[128] = "metal360";
  plist_string("CFBundleName", title, sizeof title);
  int pipefd[2];
  if (pipe(pipefd) != 0) return 1;
  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_addclose(&actions, pipefd[0]);
  posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
  posix_spawn_file_actions_addclose(&actions, pipefd[1]);
  char* argv[] = {
      "osascript", "-e",
      "on run a\n"
      "return button returned of (display dialog \"Choose how many copies to start:\" "
      "with title (item 1 of a) buttons {\"Solo (1 Copy)\", \"2 Copies\", \"4 Copies\"} "
      "default button \"Solo (1 Copy)\")\n"
      "end run",
      title, NULL};
  pid_t pid = 0;
  int err = posix_spawnp(&pid, "osascript", &actions, NULL, argv, environ);
  posix_spawn_file_actions_destroy(&actions);
  close(pipefd[1]);
  if (err != 0) {
    close(pipefd[0]);
    return 1;
  }
  char out[128] = "";
  size_t total = 0;
  while (total + 1 < sizeof out) {
    ssize_t got = read(pipefd[0], out + total, sizeof out - 1 - total);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) break;
    total += (size_t)got;
  }
  out[total] = 0;
  close(pipefd[0]);
  int st = 0;
  while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
  if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) return 0;
  if (strncmp(out, "2 Copies", 8) == 0) {
    setenv("REX_SPLIT_SCREEN_COPIES", "2", 1);
  } else if (strncmp(out, "4 Copies", 8) == 0) {
    setenv("REX_SPLIT_SCREEN_COPIES", "4", 1);
  }
  return 1;
}

// Apps started from Finder get a soft limit of 256 open files; a game with its shader caches open needs thousands.
static void raise_open_file_limit(void) {
  struct rlimit rl;
  if (getrlimit(RLIMIT_NOFILE, &rl) != 0) return;
  rlim_t want = 65536;
  if (rl.rlim_max != RLIM_INFINITY && rl.rlim_max < want) want = rl.rlim_max;
  if (rl.rlim_cur != RLIM_INFINITY && rl.rlim_cur >= want) return;
  rl.rlim_cur = want;
  if (setrlimit(RLIMIT_NOFILE, &rl) != 0) {
    rl.rlim_cur = 10240;  // OPEN_MAX: what macOS accepts when the hard limit reads as unlimited
    setrlimit(RLIMIT_NOFILE, &rl);
  }
}

static int is_dir(const char* p) {
  struct stat st;
  return stat(p, &st) == 0 && S_ISDIR(st.st_mode);
}

static void mkdirs(const char* path) {
  char tmp[PATH_MAX];
  snprintf(tmp, sizeof tmp, "%s", path);
  for (char* p = tmp + 1; *p; ++p) {
    if (*p == '/') {
      *p = 0;
      mkdir(tmp, 0755);
      *p = '/';
    }
  }
  mkdir(tmp, 0755);
}

static int first_line(const char* file, char* out, size_t n) {
  FILE* f = fopen(file, "r");
  if (!f) return 0;
  int ok = fgets(out, (int)n, f) != NULL;
  fclose(f);
  if (ok) out[strcspn(out, "\r\n")] = 0;
  return ok && out[0];
}

int main(int argc, char** argv) {
  char exe[PATH_MAX], macos[PATH_MAX], game[128], support_name[128], data_env[128] = "";
  uint32_t sz = sizeof exe;
  if (_NSGetExecutablePath(exe, &sz) != 0) return 70;
  char real[PATH_MAX];
  if (!realpath(exe, real)) return 70;
  snprintf(macos, sizeof macos, "%s", real);
  *strrchr(macos, '/') = 0;
  if (!plist_string("Metal360Game", game, sizeof game)) return fail(70, "Info.plist has no Metal360Game: build the app again.");
  if (!plist_string("Metal360SupportName", support_name, sizeof support_name)) snprintf(support_name, sizeof support_name, "%s", game);
  plist_string("Metal360DataEnv", data_env, sizeof data_env);

  const char* home = getenv("HOME");
  if (!home) return 70;
  char support[PATH_MAX], logs[PATH_MAX], data[PATH_MAX] = "", tmp[PATH_MAX];
  const char* support_override = getenv("METAL360_SUPPORT_DIR");
  const char* logs_override = getenv("METAL360_LOG_DIR");
  if (support_override && support_override[0]) {
    snprintf(support, sizeof support, "%s", support_override);
  } else {
    snprintf(support, sizeof support, "%s/Library/Application Support/%s", home, support_name);
  }
  if (logs_override && logs_override[0]) {
    snprintf(logs, sizeof logs, "%s", logs_override);
  } else {
    snprintf(logs, sizeof logs, "%s/Library/Logs/%s", home, support_name);
  }
  mkdirs(support);
  mkdirs(logs);

  const char* env = data_env[0] ? getenv(data_env) : NULL;
  if (env && is_dir(env)) {
    snprintf(data, sizeof data, "%s", env);
  } else {
    snprintf(tmp, sizeof tmp, "%s/data_path.txt", support);
    char line[PATH_MAX];
    if (first_line(tmp, line, sizeof line) && is_dir(line)) {
      snprintf(data, sizeof data, "%s", line);
    } else if (plist_string("Metal360DataPath", line, sizeof line) && is_dir(line)) {
      snprintf(data, sizeof data, "%s", line);
    } else {
      snprintf(tmp, sizeof tmp, "%s/../Resources/data", macos);
      if (is_dir(tmp) && realpath(tmp, data)) {}
    }
  }
  if (!data[0]) {
    char msg[PATH_MAX + 128];
    snprintf(msg, sizeof msg, "No game data folder. Set %s or write its path into %s/data_path.txt.",
             data_env[0] ? data_env : "the data variable", support);
    return fail(71, msg);
  }

  char child[PATH_MAX], root[PATH_MAX + 32], update[PATH_MAX + 32];
  char user[PATH_MAX + 32], logf[PATH_MAX + 64], cache[PATH_MAX + 32];
  snprintf(child, sizeof child, "%s/%s", macos, game);
  snprintf(root, sizeof root, "--game_data_root=%s/game", data);
  snprintf(update, sizeof update, "--update_data_root=%s/update", data);
  snprintf(user, sizeof user, "--user_data_root=%s", support);
  // Shader and pipeline caches; the engine opens no shader storage at all when this is empty.
  snprintf(cache, sizeof cache, "--cache_root=%s/cache", support);
  time_t t = time(NULL);
  struct tm tm;
  localtime_r(&t, &tm);
  char stamp[32];
  strftime(stamp, sizeof stamp, "%Y%m%d-%H%M%S", &tm);
  snprintf(logf, sizeof logf, "--log_file=%s/%s-%s.log", logs, game, stamp);

  char* args[256];
  int n = 0;
  args[n++] = child;
  args[n++] = root;
  args[n++] = update;
  args[n++] = user;
  args[n++] = cache;
  args[n++] = logf;
  // Settings live in <support>/<game>.toml even before it exists: the engine's own default is
  // ~/Library/Application Support/<game>, shared by every build and test of the game (1206: a test
  // session's saved settings there sent later launches a pad script and a dead job's folders).
  char config[PATH_MAX + 32];
  snprintf(config, sizeof config, "--config_file=%s/%s.toml", support, game);
  args[n++] = config;
  char argsfile[PATH_MAX];
  snprintf(argsfile, sizeof argsfile, "%s/args.txt", support);
  FILE* af = fopen(argsfile, "r");
  while (af && n < 200) {
    char line[1024];
    if (!fgets(line, sizeof line, af)) break;
    line[strcspn(line, "\r\n")] = 0;
    char* s = line;
    while (*s == ' ' || *s == '\t') ++s;
    if (!*s || *s == '#') continue;
    char* eq = strchr(s, '=');
    char buf[1100];
    if (s[0] != '-' && eq) {
      *eq = 0;
      char* e = eq - 1;
      while (e > s && (*e == ' ' || *e == '\t')) *e-- = 0;
      char* v = eq + 1;
      while (*v == ' ' || *v == '\t') ++v;
      snprintf(buf, sizeof buf, "--%s=%s", s, v);
      args[n++] = strdup(buf);
    } else {
      args[n++] = strdup(s);
    }
  }
  if (af) fclose(af);
  for (int i = 1; i < argc && n < 254; ++i) {
    if (strncmp(argv[i], "-psn_", 5) == 0) continue;
    args[n++] = argv[i];
  }
  args[n] = NULL;

  raise_open_file_limit();  // the child inherits it
  if (!maybe_pick_split_screen()) return 0;
  pid_t pid;
  int err = posix_spawn(&pid, child, NULL, NULL, args, environ);
  if (err != 0) {
    char msg[PATH_MAX + 64];
    snprintf(msg, sizeof msg, "Cannot start %s: %s", child, strerror(err));
    return fail(72, msg);
  }
  g_child = pid;
  struct sigaction fwd = {0};
  fwd.sa_sigaction = forward;
  fwd.sa_flags = SA_SIGINFO | SA_RESTART;
  sigemptyset(&fwd.sa_mask);
  sigaction(SIGINT, &fwd, NULL);
  sigaction(SIGTERM, &fwd, NULL);
  sigaction(SIGHUP, &fwd, NULL);
  int status = 0;
  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
  log_exit(logs, pid, status);
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 1;
}
